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
                .query = .{ .type = "string", .description = "Words to look for, for example: errdefer" },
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
                .query = .{ .type = "string", .description = "Words or part of a name, for example: ArrayList append" },
                .limit = .{ .type = "integer", .minimum = 1, .maximum = max_limit, .default = default_limit },
            },
            .required = .{"query"},
        },
        .annotations = .{ .readOnlyHint = true },
    },
    .{
        .name = "show",
        .description = "Show one item in full, by the name that search_std or search_langref returned. For a function: its documentation and source. For a type or file: its documentation, fields and public members.",
        .inputSchema = .{
            .type = "object",
            .properties = .{
                .name = .{ .type = "string", .description = "For example: std.ArrayList.append or langref:errdefer" },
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
    return switch (std.meta.stringToEnum(Name, name) orelse return null) {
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
    try std_index.writeSignature(out, decl);
    try out.writeByte('\n');
    const summary = std_index.firstLine(decl.doc);
    if (summary.len != 0) try out.print("    {s}\n", .{summary});
}

fn show(arena: Allocator, docs: *const Docs, arguments: json.ObjectMap) !Result {
    const name = nonEmptyString(arguments, "name") orelse return missing("name");
    var out: Writer.Allocating = .init(arena);

    if (docs.std_index.find(name)) |decl| {
        std_index.writeDecl(&out.writer, name, decl) catch return error.OutOfMemory;
        const full = out.written();
        const text = langref.truncateUtf8(full, max_result_bytes);
        if (text.len == full.len) return .{ .text = full };
        return .{ .text = try std.fmt.allocPrint(arena, "{s}\n\n[Cut: the first {d} of {d} bytes are shown. Use show with the full name of one member.]", .{ text, text.len, full.len }) };
    }

    // A name in std cannot be a section, so the missing sections do not matter for it.
    if (docs.langref_problem) |problem| if (!std.mem.startsWith(u8, name, "std.")) return noLangref(arena, problem);
    const id = std.mem.cutPrefix(u8, name, langref_prefix) orelse name;
    const section = docs.langref.find(id) orelse return .{
        .text = try std.fmt.allocPrint(arena, "Nothing is named \"{s}\". Use search_std or search_langref to find the name.", .{name}),
        .is_error = true,
    };
    writeSection(&out.writer, docs, section) catch return error.OutOfMemory;
    return .{ .text = out.written() };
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
        \\{"query":"dynamic value","limit":1}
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
