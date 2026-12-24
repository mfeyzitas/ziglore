//! JSON-RPC 2.0 framing and the MCP methods, protocol revision 2026-07-28.
//!
//! That revision has no handshake: every request carries its protocol version in
//! `params._meta`, so requests are handled independently and nothing is remembered
//! between them.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const build_options = @import("build_options");
const Docs = @import("docs.zig").Docs;
const langref = @import("langref.zig");
const tools = @import("tools.zig");

const protocol_version = "2026-07-28";

/// JSON-RPC and MCP error codes. The values are fixed by the specifications.
const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    unsupported_protocol_version = -32022,
};

/// Sent with every result so that a client can identify the server without a session.
const result_meta = .{
    .@"io.modelcontextprotocol/serverInfo" = .{
        .name = "ziglore",
        .version = build_options.version,
    },
};

/// Zero makes a cached reply stale at once. The tool list can change when the
/// server is upgraded, and asking a local process again costs almost nothing.
const cache_ttl_ms = 0;

/// How much memory the server keeps from one request for the next. The largest normal
/// request is a search for a word that is in almost every name, such as "std". It needs
/// about 1.1 MB, so with this limit normal use does not allocate again. A message with
/// deep nesting can need 200 MB, which must not stay until the server exits.
const max_retained_bytes = 2 * 1024 * 1024;

/// Answers newline-delimited requests from `in` on `out` until `in` ends, which is
/// how a client asks a stdio server to stop.
///
/// The longest accepted message is the buffer capacity of `in`. Longer ones are
/// skipped and answered with an error, so one bad message does not end the server.
pub fn serve(gpa: Allocator, docs: *const Docs, in: *Reader, out: *Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    while (true) {
        // Everything allocated for one request dies here, in one step.
        _ = arena_state.reset(.{ .retain_with_limit = max_retained_bytes });

        const line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try writeError(out, null, .invalid_request, "Message too long");
                try out.flush();
                _ = in.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                    error.EndOfStream => return,
                    error.ReadFailed => |e| return e,
                };
                continue;
            },
            error.ReadFailed => |e| return e,
        } orelse return;

        try handle(arena_state.allocator(), docs, line, out);
        try out.flush();
    }
}

/// Handles one message and writes at most one response line to `out`.
/// `arena` must outlive the call only; nothing allocated from it is kept.
fn handle(arena: Allocator, docs: *const Docs, line: []const u8, out: *Writer) !void {
    const message = json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return writeError(out, null, .parse_error, "Parse error"),
    };
    if (message != .object) return writeError(out, null, .invalid_request, "Expected a JSON object");
    const request = message.object;

    // A message without an id is a notification, and those never get a response.
    const id = request.get("id") orelse return;
    if (!isValidId(id)) return writeError(out, null, .invalid_request, "The id must be a string or an integer");

    const jsonrpc = getString(request, "jsonrpc") orelse "";
    if (!std.mem.eql(u8, jsonrpc, "2.0")) return writeError(out, id, .invalid_request, "Expected jsonrpc 2.0");
    const method = getString(request, "method") orelse
        return writeError(out, id, .invalid_request, "Missing method");
    const params = getObject(request, "params") orelse json.ObjectMap.empty;

    // Only clients older than 2026-07-28 send this. They cannot continue, so the
    // message has to tell the user why.
    if (std.mem.eql(u8, method, "initialize")) {
        return writeUnsupportedVersion(out, id, getString(params, "protocolVersion") orelse "unknown");
    }

    const meta = getObject(params, "_meta") orelse json.ObjectMap.empty;
    const requested = getString(meta, "io.modelcontextprotocol/protocolVersion") orelse
        return writeError(out, id, .invalid_params, "Missing _meta field io.modelcontextprotocol/protocolVersion");
    // Checked before the other fields, because their rules belong to a version.
    if (!std.mem.eql(u8, requested, protocol_version)) return writeUnsupportedVersion(out, id, requested);
    if (getObject(meta, "io.modelcontextprotocol/clientCapabilities") == null)
        return writeError(out, id, .invalid_params, "Missing _meta field io.modelcontextprotocol/clientCapabilities");

    if (std.mem.eql(u8, method, "server/discover")) {
        return writeResult(out, id, .{
            .resultType = "complete",
            .supportedVersions = .{protocol_version},
            .capabilities = .{ .tools = struct {}{} },
            .ttlMs = cache_ttl_ms,
            .cacheScope = "public",
            ._meta = result_meta,
        });
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        return writeResult(out, id, .{
            .resultType = "complete",
            .tools = tools.definitions,
            .ttlMs = cache_ttl_ms,
            .cacheScope = "public",
            ._meta = result_meta,
        });
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const name = getString(params, "name") orelse
            return writeError(out, id, .invalid_params, "Missing tool name");
        const arguments = getObject(params, "arguments") orelse json.ObjectMap.empty;
        const result = try tools.call(arena, docs, name, arguments) orelse {
            const text = try std.fmt.allocPrint(arena, "Unknown tool: {s}", .{langref.truncateUtf8(name, 100)});
            return writeError(out, id, .invalid_params, text);
        };
        return writeResult(out, id, .{
            .resultType = "complete",
            .content = .{.{ .type = "text", .text = result.text }},
            .isError = result.is_error,
            ._meta = result_meta,
        });
    }
    return writeError(out, id, .method_not_found, "Method not found");
}

/// MCP is stricter than JSON-RPC here: null and fractional ids are not allowed.
fn isValidId(id: json.Value) bool {
    return switch (id) {
        .string, .integer => true,
        // Integers that do not fit in an i64 arrive as text.
        .number_string => |text| json.isNumberFormattedLikeAnInteger(text),
        else => false,
    };
}

/// The string at `key`, or null if it is absent or has another type.
fn getString(object: json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

/// The object at `key`, or null if it is absent or has another type.
fn getObject(object: json.ObjectMap, key: []const u8) ?json.ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn writeResult(out: *Writer, id: json.Value, result: anytype) Writer.Error!void {
    try writeMessage(out, .{ .jsonrpc = "2.0", .id = id, .result = result });
}

/// `id` is null if it could not be read. MCP then wants the field to be absent, unlike
/// plain JSON-RPC, which sends a null id.
fn writeError(out: *Writer, id: ?json.Value, code: ErrorCode, message: []const u8) Writer.Error!void {
    try writeMessage(out, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = @backingInt(code), .message = message },
    });
}

/// Clients read `data.supported` to retry with a version that works.
fn writeUnsupportedVersion(out: *Writer, id: json.Value, requested: []const u8) Writer.Error!void {
    try writeMessage(out, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{
            .code = @backingInt(ErrorCode.unsupported_protocol_version),
            .message = "Unsupported protocol version. This server supports " ++ protocol_version,
            .data = .{ .supported = .{protocol_version}, .requested = requested },
        },
    });
}

/// Minified JSON contains no raw newline, so the newline is a safe terminator.
fn writeMessage(out: *Writer, message: anytype) Writer.Error!void {
    try json.Stringify.value(message, .{ .emit_null_optional_fields = false }, out);
    try out.writeByte('\n');
}

/// The `_meta` that a valid request carries.
const test_meta =
    \\"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}
;
const test_server_info =
    \\"_meta":{"io.modelcontextprotocol/serverInfo":{"name":"ziglore","version":"
++ build_options.version ++
    \\"}}
;

/// Runs `input` through a whole server and compares everything that it writes.
fn expectOutput(input: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const docs: Docs = try .forTesting(arena.allocator());
    var in: Reader = .fixed(input);
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serve(std.testing.allocator, &docs, &in, &out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "server/discover reports the version and the tools capability" {
    try expectOutput(
        \\{"jsonrpc":"2.0","id":"a","method":"server/discover","params":{
    ++ test_meta ++ "}}\n",
        \\{"jsonrpc":"2.0","id":"a","result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"ttlMs":0,"cacheScope":"public",
    ++ test_server_info ++ "}}\n");
}

test "tools/call returns the text of the tool" {
    try expectOutput(
        \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"show","arguments":{"name":"defer"},
    ++ test_meta ++ "}}\n",
        \\{"jsonrpc":"2.0","id":7,"result":{"resultType":"complete","content":[{"type":"text","text":"defer (Zig 0.0.0 language reference)\n\nRuns an expression at scope exit."}],"isError":false,
    ++ test_server_info ++ "}}\n");
}

test "unknown methods and unknown tools have different error codes" {
    try expectOutput(
        \\{"jsonrpc":"2.0","id":1,"method":"nope","params":{
    ++ test_meta ++
        \\}}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x\ny",
    ++ test_meta ++ "}}\n",
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"Unknown tool: x\ny"}}
        \\
    );
}

test "initialize and other versions get the supported version" {
    try expectOutput(
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"1900-01-01"}}}
        \\
    ,
        \\{"jsonrpc":"2.0","id":0,"error":{"code":-32022,"message":"Unsupported protocol version. This server supports 2026-07-28","data":{"supported":["2026-07-28"],"requested":"2025-11-25"}}}
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32022,"message":"Unsupported protocol version. This server supports 2026-07-28","data":{"supported":["2026-07-28"],"requested":"1900-01-01"}}}
        \\
    );
}

test "required _meta fields are enforced" {
    try expectOutput(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        \\
    ,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Missing _meta field io.modelcontextprotocol/protocolVersion"}}
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"Missing _meta field io.modelcontextprotocol/clientCapabilities"}}
        \\
    );
}

test "malformed messages get an error and do not end the server" {
    try expectOutput(
        \\{"jsonrpc":
        \\[]
        \\{"jsonrpc":"2.0","id":null,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":1.5,"method":"tools/list"}
        \\{"id":3,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":99999999999999999999}
        \\
    ,
        \\{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"}}
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Expected a JSON object"}}
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"The id must be a string or an integer"}}
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"The id must be a string or an integer"}}
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32600,"message":"Expected jsonrpc 2.0"}}
        \\{"jsonrpc":"2.0","id":99999999999999999999,"error":{"code":-32600,"message":"Missing method"}}
        \\
    );
}

test "notifications and empty input get no response" {
    try expectOutput("", "");
    try expectOutput(
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}
    , "");
}

test "tools/list describes every tool" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs: Docs = try .forTesting(arena);
    var out: Writer.Allocating = .init(arena);
    try handle(arena, &docs,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{
    ++ test_meta ++ "}}", &out.writer);

    const Response = struct {
        id: u32,
        result: struct {
            resultType: []const u8,
            ttlMs: u32,
            cacheScope: []const u8,
            tools: []const struct {
                name: []const u8,
                description: []const u8,
                inputSchema: struct { type: []const u8, properties: json.Value, required: []const []const u8 },
            },
        },
    };
    const response = try json.parseFromSliceLeaky(Response, arena, out.written(), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("complete", response.result.resultType);
    try std.testing.expectEqualStrings("public", response.result.cacheScope);
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "search_langref", "query" },
        .{ "search_std", "query" },
        .{ "show", "name" },
    };
    try std.testing.expectEqual(expected.len, response.result.tools.len);
    for (expected, response.result.tools) |e, tool| {
        try std.testing.expectEqualStrings(e[0], tool.name);
        try std.testing.expectEqualStrings("object", tool.inputSchema.type);
        try std.testing.expectEqual(1, tool.inputSchema.required.len);
        try std.testing.expectEqualStrings(e[1], tool.inputSchema.required[0]);
        try std.testing.expect(tool.inputSchema.properties.object.contains(e[1]));
    }
}

test "a mistake in a tool call is a result with isError" {
    try expectOutput(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"show","arguments":{},
    ++ test_meta ++ "}}\n",
        \\{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","content":[{"type":"text","text":"Missing argument: name (a string that is not empty)"}],"isError":true,
    ++ test_server_info ++ "}}\n");
}

test "a message that is too long gets an error and does not end the server" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const docs: Docs = try .forTesting(arena.allocator());
    const too_long: [100]u8 = @splat('x');
    var input: Reader = .fixed(too_long ++ "\n[]\n" ++ too_long);
    // The capacity of this buffer is the longest message.
    var buffer: [40]u8 = undefined;
    var in = input.limited(.unlimited, &buffer);
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serve(std.testing.allocator, &docs, &in.interface, &out.writer);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Message too long"}}
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Expected a JSON object"}}
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Message too long"}}
        \\
    , out.written());
}

/// A writer that records, each time it is flushed, how many bytes the server holds.
const MemoryProbe = struct {
    gpa: std.testing.FailingAllocator,
    held: [6]usize = undefined,
    flushes: usize = 0,
    writer: Writer,

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const probe: *MemoryProbe = @alignCast(@fieldParentPtr("writer", w));
        probe.held[probe.flushes] = probe.gpa.allocated_bytes - probe.gpa.freed_bytes;
        probe.flushes += 1;
        w.end = 0;
        return Writer.countSplat(data, splat);
    }
};

test "each response is flushed, and the memory of a large request is released" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const docs: Docs = try .forTesting(arena.allocator());
    // Deep nesting needs the most memory for its size, also if the parser then fails.
    const large: [100_000]u8 = @splat('[');
    // The last but one is too long for the buffer, which is answered in another place.
    var input: Reader = .fixed(large ++ "\n[]\n" ++ large ++ "\n[]\n" ++ large ++ large ++ "\n[]\n");
    var in_buffer: [large.len + 1]u8 = undefined;
    var in = input.limited(.unlimited, &in_buffer);
    var buffer: [256]u8 = undefined;
    var probe: MemoryProbe = .{
        .gpa = .init(std.testing.allocator, .{}),
        .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = MemoryProbe.drain } },
    };
    try serve(probe.gpa.allocator(), &docs, &in.interface, &probe.writer);

    try std.testing.expectEqual(6, probe.flushes);
    // Otherwise the messages are too small to show anything.
    try std.testing.expect(probe.held[0] > 2 * max_retained_bytes);
    try std.testing.expect(probe.held[1] <= max_retained_bytes + 1024);
    try std.testing.expect(probe.held[3] <= max_retained_bytes + 1024);
}
