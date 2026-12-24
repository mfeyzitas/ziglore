const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The version lives only in build.zig.zon; the server reports it to clients.
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addOptions("build_options", options);

    const exe = b.addExecutable(.{ .name = "ziglore", .root_module = root });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the server on stdin and stdout").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
