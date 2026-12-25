const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zig_ai_sdk", .{ .target = target, .optimize = optimize });

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "provider", "provider-utils", "ai", "fal" }) |name| {
        root.addImport(name, sdk.module(name));
    }

    const exe = b.addExecutable(.{ .name = "falq", .root_module = root });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
