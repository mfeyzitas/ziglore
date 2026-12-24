//! The MCP tools: their definitions, argument checks, and text output.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Docs = @import("docs.zig").Docs;
const langref = @import("langref.zig");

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
        .name = "show",
        .description = "Show one section of the Zig language reference in full, by the name that search_langref returned.",
        .inputSchema = .{
            .type = "object",
            .properties = .{
                .name = .{ .type = "string", .description = "For example: langref:errdefer" },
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

const Name = enum { search_langref, show };

/// Runs a tool. Returns null if there is no tool with that name.
pub fn call(arena: Allocator, docs: *const Docs, name: []const u8, arguments: json.ObjectMap) error{OutOfMemory}!?Result {
    return switch (std.meta.stringToEnum(Name, name) orelse return null) {
        .search_langref => try searchLangref(arena, docs, arguments),
        .show => try show(arena, docs, arguments),
    };
}

fn searchLangref(arena: Allocator, docs: *const Docs, arguments: json.ObjectMap) !Result {
    const query = nonEmptyString(arguments, "query") orelse return missing("query");
    const limit = parseLimit(arguments) orelse return .{
        .text = std.fmt.comptimePrint("limit must be an integer from 1 to {d}", .{max_limit}),
        .is_error = true,
    };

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

fn show(arena: Allocator, docs: *const Docs, arguments: json.ObjectMap) !Result {
    const name = nonEmptyString(arguments, "name") orelse return missing("name");
    const id = std.mem.cutPrefix(u8, name, langref_prefix) orelse name;
    const section = docs.langref.find(id) orelse return .{
        .text = try std.fmt.allocPrint(arena, "Nothing is named \"{s}\". Use search_langref to find the name.", .{name}),
        .is_error = true,
    };

    var out: Writer.Allocating = .init(arena);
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
    const docs: Docs = .{ .zig_version = "0.0.0", .langref = try .parse(arena, langref.test_html) };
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
    , .{ .text = "Nothing is named \"zebra\". Use search_langref to find the name.", .is_error = true });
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
