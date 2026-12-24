//! Finds the documentation of the installed Zig version and loads it into memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Langref = @import("langref.zig").Langref;

pub const Docs = struct {
    zig_version: []const u8,
    langref: Langref,

    /// Asks the `zig` in PATH where its files are, so the documentation always
    /// belongs to the active compiler. Everything is allocated in `arena`.
    pub fn load(arena: Allocator, io: Io) !Docs {
        const env = try zigEnv(arena, io);
        const html = try readLangref(arena, io, env.lib_dir);
        return .{ .zig_version = env.version, .langref = try .parse(arena, html) };
    }
};

/// The fields of `zig env` that are used here.
const ZigEnv = struct {
    lib_dir: []const u8,
    version: []const u8,
};

fn zigEnv(arena: Allocator, io: Io) !ZigEnv {
    const result = std.process.run(arena, io, .{ .argv = &.{ "zig", "env" } }) catch |err| {
        std.log.err("cannot run `zig env`: {t}. Is zig in PATH?", .{err});
        return err;
    };
    if (!result.term.success()) {
        std.log.err("`zig env` failed: {s}", .{result.stderr});
        return error.ZigEnvFailed;
    }
    return parseZigEnv(arena, result.stdout);
}

fn parseZigEnv(arena: Allocator, source: []const u8) !ZigEnv {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(ZigEnv, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, source, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log("zig env");
        return err;
    };
}

/// `langref.html` relative to `lib_dir`. The official tarball has `lib` and `doc`
/// next to each other; Homebrew has `lib/zig` and `doc`. The tarball layout is tried
/// first, because the other path leaves the installation directory there.
const langref_paths = [_][]const u8{
    "../doc/langref.html",
    "../../doc/langref.html",
};

fn readLangref(arena: Allocator, io: Io, lib_dir: []const u8) ![]const u8 {
    for (langref_paths) |relative| {
        const path = try std.fs.path.join(arena, &.{ lib_dir, relative });
        return Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    std.log.err("no doc/langref.html near {s}", .{lib_dir});
    return error.LangrefNotFound;
}

test "zig env output" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const env = try parseZigEnv(arena.allocator(),
        \\.{
        \\    .zig_exe = "/z/zig",
        \\    .lib_dir = "/z/lib",
        \\    .version = "0.17.1",
        \\    .env = .{ .ZIG_LIB_DIR = null, .HOME = "/h" },
        \\}
    );
    try std.testing.expectEqualStrings("/z/lib", env.lib_dir);
    try std.testing.expectEqualStrings("0.17.1", env.version);
}
