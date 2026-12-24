//! The MCP tools: their definitions, argument checks, and text output.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Docs = @import("docs.zig").Docs;
const langref = @import("langref.zig");
const std_index = @import("std_index.zig");

const default_limit = 10;
const max_limit = 50;

/// The time of a search grows with the length of the query, and replies quote the
/// argument. The longest name in the standard library has 105 bytes.
const max_argument_bytes = 200;

/// Keeps one result from filling the context window of the model.
const max_result_bytes = 40_000;

/// Prefix of the names that `search_langref` prints and `show` accepts.
const langref_prefix = "langref:";

/// Serialized as the `tools` array of a `tools/list` result.
pub const definitions = .{
    .{
        .name = "search_langref",
        .description = "Search the Zig language reference of the installed Zig version: syntax, types, builtins such as @intCast, and language rules. Returns section names for the show tool.",
        .inputSchema = .{
            .type = "object",
            .properties = .{
                .query = .{ .type = "string", .maxLength = max_argument_bytes, .description = "Words to look for, for example: errdefer" },
                .limit = .{ .type = "integer", .minimum = 1, .maximum = max_limit, .default = default_limit },
            },
            .required = .{"query"},
        },
        .annotations = .{ .readOnlyHint = true },
    },
    .{
        .name = "search_std",
        .description = "Search the public declarations in the standard library of the installed Zig version, by words in the name or doc comment. Use it to check that an API exists and how to call it, because Zig changes its API between versions.",
        .inputSchema = .{
            .type = "object",
            .properties = .{
                .query = .{ .type = "string", .maxLength = max_argument_bytes, .description = "Words or part of a name, for example: ArrayList append" },
                .limit = .{ .type = "integer", .minimum = 1, .maximum = max_limit, .default = default_limit },
            },
            .required = .{"query"},
        },
        .annotations = .{ .readOnlyHint = true },
    },
    .{
        .name = "show",
        .description = "Show one item in full, by the name that search_std or search_langref returned, or as code names it. For a function: its documentation and source. For a type or file: its documentation, fields and public members.",
        .inputSchema = .{
            .type = "object",
            .properties = .{
                .name = .{ .type = "string", .maxLength = max_argument_bytes, .description = "For example: std.ArrayList.append or langref:errdefer" },
            },
            .required = .{"name"},
        },
        .annotations = .{ .readOnlyHint = true },
    },
};

/// `is_error` marks a mistake that the model can correct, such as a wrong name.
/// MCP reports those as normal results, because clients hide protocol errors from it.
pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
};

const Name = enum { search_langref, search_std, show };

/// Runs a tool. Returns null if there is no tool with that name.
pub fn call(arena: Allocator, docs: *const Docs, name: []const u8, arguments: json.ObjectMap) error{OutOfMemory}!?Result {
    const tool = std.meta.stringToEnum(Name, name) orelse return null;
    for ([_][]const u8{ "query", "name" }) |key| {
        const value = arguments.get(key) orelse continue;
        if (value == .string and value.string.len > max_argument_bytes) return .{
            .text = try std.fmt.allocPrint(arena, "{s} is too long: {d} bytes, and the limit is {d}. Use a few words or one name.", .{ key, value.string.len, max_argument_bytes }),
            .is_error = true,
        };
    }
    return switch (tool) {
        .search_langref => try searchLangref(arena, docs, arguments),
        .search_std => try searchStd(arena, docs, arguments),
        .show => try show(arena, docs, arguments),
    };
}

fn searchLangref(arena: Allocator, docs: *const Docs, arguments: json.ObjectMap) !Result {
    const query = nonEmptyString(arguments, "query") orelse return missing("query");
    const limit = parseLimit(arguments) orelse return invalid_limit;

    if (docs.langref_problem) |problem| return noLangref(arena, problem);
    const matches = try docs.langref.search(arena, query, limit);
    if (matches.len == 0) return .{
        .text = try std.fmt.allocPrint(arena, "No section of the Zig {s} language reference matches \"{s}\".", .{ docs.zig_version, query }),
    };

    var out: Writer.Allocating = .init(arena);
    for (matches) |match| {
        out.writer.print("{s}{s} ({s})\n    {s}\n", .{
            langref_prefix, match.section.id, match.section.title, match.excerpt,
        }) catch return error.OutOfMemory;
    }
    return .{ .text = out.written() };
}

fn searchStd(arena: Allocator, docs: *const Docs, arguments: json.ObjectMap) !Result {
    const query = nonEmptyString(arguments, "query") orelse return missing("query");
    const limit = parseLimit(arguments) orelse return invalid_limit;

    const matches = try docs.std_index.search(arena, query, limit);
    if (matches.len == 0) return .{
        .text = try std.fmt.allocPrint(arena, "No public declaration in the Zig {s} standard library matches \"{s}\".", .{ docs.zig_version, query }),
    };

    var out: Writer.Allocating = .init(arena);
    for (matches) |match| writeMatch(&out.writer, match) catch return error.OutOfMemory;
    return .{ .text = out.written() };
}

fn writeMatch(out: *Writer, match: std_index.Match) Writer.Error!void {
    const decl = match.entry.decl;
    try out.print("{s} ({s}, ", .{ match.entry.name, std_index.kind(decl) });
    try std_index.writeLocation(out, decl.target.?);
    try out.writeAll(")\n    ");
    try std_index.writeUsage(out, decl);
    try out.writeByte('\n');
    const summary = std_index.firstLine(decl.doc);
    if (summary.len != 0) try out.print("    {s}\n", .{summary});
}

fn show(arena: Allocator, docs: *const Docs, arguments: json.ObjectMap) !Result {
    const given = nonEmptyString(arguments, "name") orelse return missing("name");
    const name = try withoutArguments(arena, given);
    if (docs.std_index.lookup(name)) |found| return showStd(arena, docs, found);

    if (docs.langref.find(std.mem.cutPrefix(u8, name, langref_prefix) orelse name)) |section| {
        var out: Writer.Allocating = .init(arena);
        writeSection(&out.writer, docs, section) catch return error.OutOfMemory;
        return .{ .text = out.written() };
    }

    // Users write `mem.eql` as often as `std.mem.eql`.
    const std_name = try std.mem.concat(arena, u8, &.{ "std.", name });
    const found = docs.std_index.lookup(std_name).?;
    if (found.decl != null) return showStd(arena, docs, found);
    if (docs.langref_problem) |problem| return noLangref(arena, problem);
    return .{
        .text = try std.fmt.allocPrint(arena, "Nothing is named \"{s}\". Use search_std or search_langref to find the name.", .{given}),
        .is_error = true,
    };
}

fn showStd(arena: Allocator, docs: *const Docs, found: std_index.Lookup) !Result {
    var out: Writer.Allocating = .init(arena);
    if (found.missing.len != 0) {
        if (std_index.writeField(&out.writer, found) catch return error.OutOfMemory) return .{ .text = out.written() };
        if (found.decl == null or found.decl.?.namespace != null) return .{
            .text = try std.fmt.allocPrint(arena, "{s} has no public declaration or field \"{s}\". Use show with {s} to see what it has, or search_std to find the name.", .{
                found.name, std.mem.sliceTo(found.missing, '.'), found.name,
            }),
            .is_error = true,
        };
        out.writer.print("{s} exists, but its members cannot be listed, so \"{s}\" can exist too. This is {s}:\n\n", .{
            found.name, found.missing, found.name,
        }) catch return error.OutOfMemory;
    }
    if (found.decl) |decl| {
        std_index.writeDecl(&out.writer, found.name, decl) catch return error.OutOfMemory;
    } else {
        docs.std_index.writeRoot(&out.writer) catch return error.OutOfMemory;
    }
    const full = out.written();
    if (full.len <= max_result_bytes) return .{ .text = full };

    const text = full[0 .. std.mem.findScalarLast(u8, full[0..max_result_bytes], '\n') orelse 0];
    var cut: Writer.Allocating = .init(arena);
    writeCut(&cut.writer, found, text, full.len) catch return error.OutOfMemory;
    return .{ .text = cut.written() };
}

/// Writes `text`, the start of a result that is too long, and how to get the rest.
fn writeCut(out: *Writer, found: std_index.Lookup, text: []const u8, full_len: usize) Writer.Error!void {
    try out.print("{s}\n\n[Cut: the first {d} of {d} bytes are shown. ", .{ text, text.len, full_len });
    if (found.decl) |decl| if (decl.namespace == null) {
        try out.writeAll("The source is at ");
        try std_index.writeLocation(out, decl.target.?);
        return out.writeAll(" in the standard library.]");
    };
    try out.print("Use search_std to find the other members of {s}, then show with the full name of one member.]", .{found.name});
}

/// Removes each `(...)`, so that `std.ArrayList(u8).append(gpa, 1)` gives the name of
/// the function that this code calls.
fn withoutArguments(arena: Allocator, name: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    for (name) |byte| switch (byte) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        else => if (depth == 0) try result.append(arena, byte),
    };
    return result.items;
}

fn writeSection(out: *Writer, docs: *const Docs, section: *const langref.Section) Writer.Error!void {
    try out.print("{s} (Zig {s} language reference)\n\n", .{ section.title, docs.zig_version });
    const text = langref.truncateUtf8(section.text, max_result_bytes);
    try out.writeAll(text);
    if (text.len < section.text.len) {
        try out.print("\n\n[Cut: the first {d} of {d} bytes are shown.]", .{ text.len, section.text.len });
    }

    const subsections = docs.langref.subsections(section);
    if (subsections.len == 0) return;
    try out.writeAll("\n\nSubsections:\n");
    for (subsections) |subsection| {
        try out.splatByteAll(' ', (subsection.level - section.level - 1) * 2);
        try out.print("- {s}{s} ({s})\n", .{ langref_prefix, subsection.id, subsection.title });
    }
}

/// An error and not an empty result, which would say that Zig has no such feature.
fn noLangref(arena: Allocator, problem: []const u8) !Result {
    return .{
        .text = try std.fmt.allocPrint(arena, "The language reference of this Zig installation is not available: {s}. search_std, and show for names that start with std., still work.", .{problem}),
        .is_error = true,
    };
}

const invalid_limit: Result = .{
    .text = std.fmt.comptimePrint("limit must be an integer from 1 to {d}", .{max_limit}),
    .is_error = true,
};

fn missing(comptime argument: []const u8) Result {
    return .{ .text = "Missing argument: " ++ argument ++ " (a string that is not empty)", .is_error = true };
}

fn nonEmptyString(arguments: json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = arguments.get(key) orelse return null;
    if (value != .string) return null;
    const trimmed = std.mem.trim(u8, value.string, &std.ascii.whitespace);
    return if (trimmed.len == 0) null else trimmed;
}

/// The limit argument or its default. Null means that the value is not acceptable.
fn parseLimit(arguments: json.ObjectMap) ?usize {
    const value = arguments.get("limit") orelse return default_limit;
    if (value != .integer or value.integer < 1 or value.integer > max_limit) return null;
    return @intCast(value.integer);
}

fn expectCall(name: []const u8, arguments: []const u8, expected: ?Result) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs: Docs = try .forTesting(arena);
    const parsed = try json.parseFromSliceLeaky(json.Value, arena, arguments, .{});
    const actual = try call(arena, &docs, name, parsed.object);
    if (expected == null) return std.testing.expectEqual(null, actual);
    try std.testing.expectEqualStrings(expected.?.text, actual.?.text);
    try std.testing.expectEqual(expected.?.is_error, actual.?.is_error);
}

test "search_langref" {
    try expectCall("search_langref",
        \\{"query":"overflow performs"}
    , .{ .text = "langref:addWithOverflow (@addWithOverflow)\n    Performs `a + b`.\n" });
    try expectCall("search_langref",
        \\{"query":"zebra"}
    , .{ .text = "No section of the Zig 0.0.0 language reference matches \"zebra\"." });
}

test "search_std" {
    try expectCall("search_std",
        \\{"query":"json value","limit":1}
    , .{ .text =
        \\std.json.Value (union, json/dynamic.zig:1)
        \\    pub const Value = @import("json/dynamic.zig").Value
        \\    Any JSON value.
        \\
    });
    try expectCall("search_std",
        \\{"query":"zebra"}
    , .{ .text = "No public declaration in the Zig 0.0.0 standard library matches \"zebra\"." });
}

test "show finds declarations" {
    try expectCall("show",
        \\{"name":"std.Io.Reader.read"}
    , .{ .text = "std.Io.Reader.read (function, Io/Reader.zig:5)\n\npub fn read() void {}\n" });
}

test "show" {
    const memory =
        \\Memory (Zig 0.0.0 language reference)
        \\
        \\Choose an allocator.
        \\
        \\Subsections:
        \\- langref:defer (defer)
        \\- langref:errdefer (errdefer)
        \\
    ;
    try expectCall("show",
        \\{"name":"langref:Memory"}
    , .{ .text = memory });
    try expectCall("show",
        \\{"name":" memory "}
    , .{ .text = memory });
    try expectCall("show",
        \\{"name":"zebra"}
    , .{ .text = "Nothing is named \"zebra\". Use search_std or search_langref to find the name.", .is_error = true });
}

test "show never denies a name that it only could not follow" {
    try expectCall("show",
        \\{"name":"std.os.Reader.read"}
    , .{ .text =
        \\std.os exists, but its members cannot be listed, so "Reader.read" can exist too. This is std.os:
        \\
        \\std.os (conditional const, std.zig:12)
        \\
        \\The value depends on a compile-time condition. If it is a type, its members are not listed here.
        \\
        \\pub const os = if (true) Io else json
        \\
    });
    try expectCall("show",
        \\{"name":"std.Io.nope"}
    , .{ .text = "std.Io has no public declaration or field \"nope\". Use show with std.Io to see what it has, or search_std to find the name.", .is_error = true });
    try expectCall("show",
        \\{"name":"std.nope.x"}
    , .{ .text = "std has no public declaration or field \"nope\". Use show with std to see what it has, or search_std to find the name.", .is_error = true });
}

test "show finds fields and names with arguments" {
    try expectCall("show",
        \\{"name":"std.ArrayList(std.ArrayList(u8)).items"}
    , .{ .text = "std.ArrayList.items (field, array_list.zig:14)\n\n/// The contents.\nitems: []T\n" });
    try expectCall("show",
        \\{"name":"std.json.Value.null"}
    , .{ .text = "std.json.Value.null (field, json/dynamic.zig:3)\n\nnull\n" });
    try expectCall("show",
        \\{"name":"std.ArrayList.items.len"}
    , .{ .text = "std.ArrayList.items (field, array_list.zig:14)\n\n/// The contents.\nitems: []T\n\n\"len\" was not looked up, because it depends on the type of the field.\n" });
    try expectCall("show",
        \\{"name":"std.Io.Reader.read()"}
    , .{ .text = "std.Io.Reader.read (function, Io/Reader.zig:5)\n\npub fn read() void {}\n" });
    try expectCall("show",
        \\{"name":"@addWithOverflow(a, b)"}
    , .{ .text = "@addWithOverflow (Zig 0.0.0 language reference)\n\nPerforms `a + b`." });
}

/// What `show` prints about a library with only the file `std.zig`.
fn showFrom(arena: Allocator, source: [:0]const u8, name: []const u8) ![]const u8 {
    var docs: Docs = try .forTesting(arena);
    docs.std_index = try .build(arena, std_index.TestFiles{ .files = &.{.{ "std.zig", source }} });
    var arguments: json.ObjectMap = .empty;
    try arguments.put(arena, "name", .{ .string = name });
    return (try show(arena, &docs, arguments)).text;
}

/// More lines than fit in one result.
fn manyLines(arena: Allocator, comptime format: []const u8) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    for (0..max_result_bytes / format.len * 2) |i| try out.writer.print(format, .{i});
    return out.written();
}

test "show accepts std itself and names without std" {
    for ([_][]const u8{ "{\"name\":\"std.json.Value\"}", "{\"name\":\"json.Value\"}" }) |arguments| {
        try expectCall("show", arguments, .{ .text =
            \\std.json.Value (union, json/dynamic.zig:1)
            \\Alias: pub const Value = @import("json/dynamic.zig").Value
            \\
            \\Any JSON value.
            \\
            \\pub const Value = union(enum)
            \\
            \\Fields:
            \\    null,
            \\
            \\Public members:
            \\    pub fn dump() void
            \\
        });
    }
    try expectCall("show",
        \\{"name":"Io.nope"}
    , .{ .text = "std.Io has no public declaration or field \"nope\". Use show with std.Io to see what it has, or search_std to find the name.", .is_error = true });
    try expectCall("show",
        \\{"name":"langref:json"}
    , .{ .text = "Nothing is named \"langref:json\". Use search_std or search_langref to find the name.", .is_error = true });

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "std (file, std.zig)\n\nPublic members:\n    pub const a = 1\n",
        try showFrom(arena, "pub const a = 1;", "std"),
    );
}

test "a cut list of members says how to find the others" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try std.mem.concatWithSentinel(arena, u8, &.{ "pub const big = struct {\n", try manyLines(arena, "pub const member_{d} = 1;\n"), "};" }, 0);
    const text = try showFrom(arena, source, "std.big");
    try std.testing.expect(text.len < max_result_bytes + 300);
    try std.testing.expectStringEndsWith(text, " bytes are shown. Use search_std to find the other members of std.big, then show with the full name of one member.]");
}

test "a cut function names its source, and a cut enum keeps its members" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try manyLines(arena, "    call({d});\n");
    const function = try showFrom(arena, try std.mem.concatWithSentinel(arena, u8, &.{ "\npub fn long() void {\n", body, "}" }, 0), "std.long");
    try std.testing.expect(function.len < max_result_bytes + 300);
    // The cut is at the end of a line.
    try std.testing.expect(std.mem.find(u8, function, ");\n\n[Cut: ") != null);
    try std.testing.expectStringEndsWith(function, " bytes are shown. The source is at std.zig:2 in the standard library.]");

    const tags = try manyLines(arena, "    tag_{d},\n");
    const large_enum = try showFrom(arena, try std.mem.concatWithSentinel(arena, u8, &.{ "pub const Code = enum {\n", tags, "    pub fn text() void {}\n};" }, 0), "std.Code");
    try std.testing.expect(large_enum.len < max_result_bytes);
    try std.testing.expect(std.mem.find(u8, large_enum, "    tag_0,\n") != null);
    try std.testing.expect(std.mem.find(u8, large_enum, " more fields are not shown. Use show with the full name of a field.\n") != null);
    try std.testing.expectStringEndsWith(large_enum, "Public members:\n    pub fn text() void\n");
}

test "bad arguments are tool errors, and an unknown tool is null" {
    const missing_query = "Missing argument: query (a string that is not empty)";
    for ([_][]const u8{ "{}", "{\"query\":1}", "{\"query\":\"  \"}" }) |arguments| {
        try expectCall("search_langref", arguments, .{ .text = missing_query, .is_error = true });
    }
    for ([_][]const u8{ "0", "51", "1.5", "\"3\"", "-1" }) |limit| {
        var buffer: [64]u8 = undefined;
        const arguments = try std.fmt.bufPrint(&buffer, "{{\"query\":\"defer\",\"limit\":{s}}}", .{limit});
        try expectCall("search_langref", arguments, .{ .text = "limit must be an integer from 1 to 50", .is_error = true });
    }
    try expectCall("nope", "{}", null);
}

test "without a language reference only its tools report an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var docs: Docs = try .forTesting(arena);
    docs.langref = .{ .sections = &.{} };
    docs.langref_problem = "no doc/langref.html near /z/lib";

    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "search_langref", "{\"query\":\"defer\"}", true },
        .{ "show", "{\"name\":\"langref:defer\"}", true },
        .{ "show", "{\"name\":\"defer\"}", true },
        .{ "show", "{\"name\":\"std.nope\"}", false },
        .{ "show", "{\"name\":\"std.Io.Reader.read\"}", false },
        .{ "search_std", "{\"query\":\"append\"}", false },
    };
    for (cases) |case| {
        const arguments = try json.parseFromSliceLeaky(json.Value, arena, case[1], .{});
        const result = (try call(arena, &docs, case[0], arguments.object)).?;
        const names_the_cause = std.mem.find(u8, result.text, "not available: no doc/langref.html near /z/lib") != null;
        try std.testing.expectEqual(case[2], names_the_cause);
        if (names_the_cause) try std.testing.expect(result.is_error);
    }
}

test "the smallest and the largest limit are accepted" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs: Docs = try .forTesting(arena);
    for ([_][]const u8{ "search_langref", "search_std" }) |tool| {
        for ([_]i64{ 1, max_limit }) |limit| {
            var arguments: json.ObjectMap = .empty;
            try arguments.put(arena, "query", .{ .string = "read" });
            try arguments.put(arena, "limit", .{ .integer = limit });
            try std.testing.expect(!(try call(arena, &docs, tool, arguments)).?.is_error);
        }
    }
}

test "show indents the subsections of subsections" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var docs: Docs = try .forTesting(arena);
    docs.langref = try .parse(arena,
        \\<main><h2 id="a">A</h2><h3 id="b">B</h3><h4 id="c">C</h4><h3 id="d">D</h3></main>
    );
    var arguments: json.ObjectMap = .empty;
    try arguments.put(arena, "name", .{ .string = "langref:a" });
    const result = (try call(arena, &docs, "show", arguments)).?;
    try std.testing.expect(std.mem.endsWith(u8, result.text,
        \\
        \\- langref:b (B)
        \\  - langref:c (C)
        \\- langref:d (D)
        \\
    ));
}

/// A standard library with one function that is larger than one result may be.
const LargeLoader = struct {
    source: [:0]const u8,

    pub fn read(loader: LargeLoader, _: Allocator, _: []const u8) Allocator.Error!?[:0]const u8 {
        return loader.source;
    }
};

test "show cuts a large declaration and a large section, and says so" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var docs: Docs = try .forTesting(arena);

    const line = "    call(0123456789);\n";
    var source: Writer.Allocating = .init(arena);
    try source.writer.writeAll("pub fn large() void {\n");
    try source.writer.splatBytesAll(line, 2 * max_result_bytes / line.len);
    try source.writer.writeAll("}\n");
    docs.std_index = try .build(arena, LargeLoader{ .source = try arena.dupeSentinel(u8, source.written(), 0) });
    docs.langref = try .parse(arena, try std.mem.concat(arena, u8, &.{ "<main><h2 id=\"large\">Large</h2><pre>", source.written(), "</pre></main>" }));

    for ([_][]const u8{ "std.large", "langref:large" }) |name| {
        var arguments: json.ObjectMap = .empty;
        try arguments.put(arena, "name", .{ .string = name });
        const text = (try call(arena, &docs, "show", arguments)).?.text;
        try std.testing.expect(text.len > max_result_bytes / 2);
        // The rest is the heading and the message about the cut.
        try std.testing.expect(text.len < max_result_bytes + 1000);
        const start_of_last_line = std.mem.findScalarLast(u8, text, '\n').? + 1;
        try std.testing.expectEqual(null, std.mem.find(u8, line, text[start_of_last_line..]));
    }
}

test "a long argument is rejected and not quoted" {
    const longest: [max_argument_bytes]u8 = @splat('z');
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "search_langref", "query" }, .{ "search_std", "query" }, .{ "show", "name" },
    };
    for (cases) |case| {
        const tool, const key = case;
        var arguments_buffer: [300]u8 = undefined;
        var expected_buffer: [100]u8 = undefined;
        try expectCall(tool, try std.fmt.bufPrint(&arguments_buffer, "{{\"{s}\":\"{s}z\"}}", .{ key, longest }), .{
            .text = try std.fmt.bufPrint(&expected_buffer, "{s} is too long: 201 bytes, and the limit is 200. Use a few words or one name.", .{key}),
            .is_error = true,
        });
    }
    try expectCall("search_std", "{\"query\":\"" ++ longest ++ "\"}", .{
        .text = "No public declaration in the Zig 0.0.0 standard library matches \"" ++ longest ++ "\".",
    });
}
