//! ziglore: an MCP server for the documentation of the installed Zig version.

const std = @import("std");
const build_options = @import("build_options");
const Docs = @import("docs.zig").Docs;
const rpc = @import("rpc.zig");

/// Upper limit for one incoming message. Requests hold a short query, so this is
/// far more than a valid client needs.
const max_message_bytes = 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const docs: Docs = try .load(arena, init.io);
    // stdout is reserved for protocol messages, so logs go to stderr.
    std.log.info("ziglore {s}: Zig {s}, {d} language reference sections, {d} std declarations", .{
        build_options.version,
        docs.zig_version,
        docs.langref.sections.len,
        docs.std_index.entries.len,
    });

    const in_buffer = try arena.alloc(u8, max_message_bytes);
    var in = std.Io.File.stdin().readerStreaming(init.io, in_buffer);
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);

    rpc.serve(init.gpa, &docs, &in.interface, &out.interface) catch |err| switch (err) {
        // The interfaces report only that they failed. The files know the cause.
        error.ReadFailed => {
            std.log.err("cannot read stdin: {t}", .{in.err.?});
            return err;
        },
        error.WriteFailed => {
            // A client that exits without closing stdin first is a normal end.
            if (out.err.? == error.BrokenPipe) return;
            std.log.err("cannot write to stdout: {t}", .{out.err.?});
            return err;
        },
        else => return err,
    };
}

test "the version from build.zig.zon is a valid semantic version" {
    _ = try std.SemanticVersion.parse(build_options.version);
}

test {
    // Tests in other files run only if the file is referenced from a test here.
    _ = @import("docs.zig");
    _ = @import("langref.zig");
    _ = @import("match.zig");
    _ = @import("rpc.zig");
    _ = @import("std_index.zig");
    _ = @import("tools.zig");
}
