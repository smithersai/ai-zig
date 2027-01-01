//! PORT-4175: bulk embedding with Vertex AI, next to the SDK's current design.
//!
//!   zig build -Doptimize=ReleaseFast   build zig-out/bin/vxembed
//!   zig build test                     unit tests
//!   zig build probe                    try the current package (fails today)
//!   python3 compare.py --help          compare the designs on a local mock
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zig_ai_sdk", .{ .target = target, .optimize = optimize });

    const root = module(b, sdk, "src/main.zig", target, optimize);
    b.installArtifact(b.addExecutable(.{ .name = "vxembed", .root_module = root }));

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    const probe = b.step("probe", "Use the current google-vertex package");
    for ([_][]const u8{ "embedding", "language", "credential" }) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = module(b, sdk, b.fmt("probes/{s}.zig", .{name}), target, optimize),
        });
        probe.dependOn(&b.addRunArtifact(exe).step);
    }
}

fn module(
    b: *std.Build,
    sdk: *std.Build.Dependency,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "ai", "provider", "provider-utils", "google-vertex" }) |name| m.addImport(name, sdk.module(name));
    return m;
}
