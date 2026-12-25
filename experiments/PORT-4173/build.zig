const std = @import("std");

/// PORT-4173 experiment: side-by-side Gladia live captions prototype.
/// Depends on the repository root by path; nothing in the root depends on it.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zig_ai_sdk", .{ .target = target, .optimize = optimize });

    const bench = b.addExecutable(.{ .name = "gladia-live-bench", .root_module = module(b, sdk, "src/bench.zig", target, optimize) });
    b.installArtifact(bench);

    const tests = b.addTest(.{ .root_module = module(b, sdk, "src/tests.zig", target, optimize) });
    b.step("test", "Run offline unit tests").dependOn(&b.addRunArtifact(tests).step);
}

fn module(
    b: *std.Build,
    sdk: *std.Build.Dependency,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("gladia", sdk.module("gladia"));
    mod.addImport("provider-utils", sdk.module("provider-utils"));
    return mod;
}
