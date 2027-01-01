//! zig build test | zig build | zig-out/bin/demo | zig-out/bin/bench [trials [scenario]]
//! (run in this directory)
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zig_ai_sdk", .{ .target = target, .optimize = optimize });

    const tests = b.addTest(.{ .root_module = module(b, sdk, "test.zig", target, optimize) });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);

    for ([_][]const u8{ "bench", "demo" }) |name| {
        b.installArtifact(b.addExecutable(.{
            .name = name,
            .root_module = module(b, sdk, b.fmt("{s}.zig", .{name}), target, optimize),
        }));
    }
}

fn module(
    b: *std.Build,
    sdk: *std.Build.Dependency,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
    for ([_][]const u8{ "provider", "provider-utils", "huggingface", "ai" }) |name| m.addImport(name, sdk.module(name));
    return m;
}
