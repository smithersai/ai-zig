const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("sdk", .{ .target = target, .optimize = optimize });

    const live = b.addModule("hume-live-turn", .{
        .root_source_file = b.path("src/index.zig"),
        .target = target,
        .optimize = optimize,
    });
    live.addImport("provider-utils", sdk.module("provider-utils"));

    const bench = b.addExecutable(.{ .name = "bench", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    bench.root_module.addImport("live", live);
    for ([_][]const u8{ "hume", "ai", "provider", "provider-utils" }) |name| {
        bench.root_module.addImport(name, sdk.module(name));
    }
    b.installArtifact(bench);

    const tests = b.addTest(.{ .root_module = live });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
