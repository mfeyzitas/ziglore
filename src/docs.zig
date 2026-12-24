//! Finds the documentation of the installed Zig version and loads it into memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Langref = @import("langref.zig").Langref;
const StdIndex = @import("std_index.zig").StdIndex;

pub const Docs = struct {
    zig_version: []const u8,
    /// Has no sections if `langref_problem` is set.
    langref: Langref,
    /// Why the language reference is not available, as a text for the user and the
    /// model. Null if it was loaded.
    langref_problem: ?[]const u8 = null,
    std_index: StdIndex,

    /// Asks the `zig` in PATH where its files are, so the documentation always
    /// belongs to the active compiler. Everything is allocated in `arena`.
    pub fn load(arena: Allocator, io: Io) !Docs {
        const env = try zigEnv(arena, io);
        // Packages of Zig can lack this file, and its format can change. The standard
        // library is the more useful part and does not depend on it.
        const langref, const langref_problem = try loadLangref(arena, io, env.lib_dir);
        if (langref_problem) |problem| std.log.warn("{s}", .{problem});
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
            .langref_problem = langref_problem,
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

/// Returns the language reference, or an empty one and the reason for that.
fn loadLangref(arena: Allocator, io: Io, lib_dir: []const u8) Allocator.Error!struct { Langref, ?[]const u8 } {
    const empty: Langref = .{ .sections = &.{} };
    for (langref_paths) |relative| {
        const path = try std.fs.path.join(arena, &.{ lib_dir, relative });
        const html = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => |e| return e,
            else => return .{ empty, try std.fmt.allocPrint(arena, "cannot read {s}: {t}", .{ path, err }) },
        };
        const langref = Langref.parse(arena, html) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.UnexpectedLangrefFormat => return .{ empty, try std.fmt.allocPrint(arena, "{s} has an unknown format", .{path}) },
        };
        return .{ langref, null };
    }
    return .{ empty, try std.fmt.allocPrint(arena, "no doc/langref.html near {s}", .{lib_dir}) };
}

test "the language reference is found in both layouts, and is optional" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const html = @import("langref.zig").test_html;
    try tmp.dir.createDirPath(io, "tarball/lib");
    try tmp.dir.createDirPath(io, "tarball/doc");
    try tmp.dir.writeFile(io, .{ .sub_path = "tarball/doc/langref.html", .data = html });
    try tmp.dir.createDirPath(io, "homebrew/lib/zig");
    try tmp.dir.createDirPath(io, "homebrew/doc");
    try tmp.dir.writeFile(io, .{ .sub_path = "homebrew/doc/langref.html", .data = html });
    try tmp.dir.createDirPath(io, "other/lib");
    try tmp.dir.createDirPath(io, "other/doc");
    try tmp.dir.writeFile(io, .{ .sub_path = "other/doc/langref.html", .data = "<html></html>" });
    // Two levels deep, so that no path above the temporary directory is tried.
    try tmp.dir.createDirPath(io, "none/lib/zig");

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cases = [_]struct { []const u8, usize, ?[]const u8 }{
        .{ "tarball/lib", 4, null },
        .{ "homebrew/lib/zig", 4, null },
        .{ "other/lib", 0, "{lib}/../doc/langref.html has an unknown format" },
        .{ "none/lib/zig", 0, "no doc/langref.html near {lib}" },
    };
    for (cases) |case| {
        const lib_dir = try std.fs.path.join(arena, &.{ root, case[0] });
        const langref, const problem = try loadLangref(arena, io, lib_dir);
        try std.testing.expectEqual(case[1], langref.sections.len);
        const expected = case[2] orelse {
            try std.testing.expectEqual(null, problem);
            continue;
        };
        try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, arena, expected, "{lib}", lib_dir), problem.?);
    }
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
