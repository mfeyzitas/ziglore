//! ziglore: an MCP server for the documentation of the installed Zig version.

const std = @import("std");
const build_options = @import("build_options");
const rpc = @import("rpc.zig");

/// Upper limit for one incoming message. Requests hold a short query, so this is
/// far more than a valid client needs.
const max_message_bytes = 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    // stdout is reserved for protocol messages, so logs go to stderr.
    std.log.info("ziglore {s}", .{build_options.version});

    const in_buffer = try init.arena.allocator().alloc(u8, max_message_bytes);
    var in = std.Io.File.stdin().readerStreaming(init.io, in_buffer);
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);

    try rpc.serve(init.gpa, &in.interface, &out.interface);
}

test "the version from build.zig.zon is a valid semantic version" {
    _ = try std.SemanticVersion.parse(build_options.version);
}

test {
    // Tests in other files run only if the file is referenced from a test here.
    _ = rpc;
}
