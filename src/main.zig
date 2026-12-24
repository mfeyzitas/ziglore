//! ziglore: an MCP server for the documentation of the installed Zig version.

const std = @import("std");
const build_options = @import("build_options");

pub fn main() void {
    // stdout is reserved for protocol messages, so logs go to stderr.
    std.log.info("ziglore {s}", .{build_options.version});
}

test "the version from build.zig.zon is a valid semantic version" {
    _ = try std.SemanticVersion.parse(build_options.version);
}
