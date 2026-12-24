//! Finds the documentation of the installed Zig version and loads it into memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Langref = @import("langref.zig").Langref;
const StdIndex = @import("std_index.zig").StdIndex;

pub const Docs = struct {
    zig_version: []const u8,
    langref: Langref,
    std_index: StdIndex,

    /// Asks the `zig` in PATH where its files are, so the documentation always
    /// belongs to the active compiler. Everything is allocated in `arena`.
    pub fn load(arena: Allocator, io: Io) !Docs {
        const env = try zigEnv(arena, io);
        const langref = try loadLangref(arena, io, env.lib_dir);
        var std_dir = Io.Dir.cwd().openDir(io, env.std_dir, .{}) catch |err| {
            std.log.err("cannot open {s}: {t}", .{ env.std_dir, err });
            return err;
        };
        defer std_dir.close(io);
        const std_index = StdIndex.build(arena, DirLoader{ .io = io, .dir = std_dir }) catch |err| {
            std.log.err("cannot index {s}: {t}", .{ env.std_dir, err });
            return err;
        };
        return .{
            .zig_version = env.version,
            .langref = langref,
            .std_index = std_index,
        };
    }

    /// Small documents for the tests of the code that uses this struct.
    pub fn forTesting(arena: Allocator) !Docs {
        return .{
            .zig_version = "0.0.0",
            .langref = try .parse(arena, @import("langref.zig").test_html),
            .std_index = try .build(arena, @import("std_index.zig").TestLoader{}),
        };
    }
};

/// Reads source files for the index. One unreadable file must not prevent the use of
/// all the others, so it is only reported.
const DirLoader = struct {
    io: Io,
    dir: Io.Dir,

    pub fn read(loader: DirLoader, arena: Allocator, path: []const u8) Allocator.Error!?[:0]const u8 {
        return loader.dir.readFileAllocOptions(loader.io, path, arena, .unlimited, .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                std.log.warn("cannot read {s}: {t}", .{ path, err });
                return null;
            },
        };
    }
};

/// The fields of `zig env` that are used here.
const ZigEnv = struct {
    lib_dir: []const u8,
    std_dir: []const u8,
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

fn loadLangref(arena: Allocator, io: Io, lib_dir: []const u8) !Langref {
    for (langref_paths) |relative| {
        const path = try std.fs.path.join(arena, &.{ lib_dir, relative });
        const html = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                std.log.err("cannot read {s}: {t}", .{ path, err });
                return err;
            },
        };
        return Langref.parse(arena, html) catch |err| {
            std.log.err("cannot parse {s}: {t}", .{ path, err });
            return err;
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
        \\    .std_dir = "/z/lib/std",
        \\    .version = "0.17.1",
        \\    .env = .{ .ZIG_LIB_DIR = null, .HOME = "/h" },
        \\}
    );
    try std.testing.expectEqualStrings("/z/lib", env.lib_dir);
    try std.testing.expectEqualStrings("/z/lib/std", env.std_dir);
    try std.testing.expectEqualStrings("0.17.1", env.version);
}
