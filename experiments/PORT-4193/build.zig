const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("sdk", .{ .target = target, .optimize = optimize });

    const root = struct {
        fn module(bb: *std.Build, dep: *std.Build.Dependency, path: []const u8, t: std.Build.ResolvedTarget, o: std.builtin.OptimizeMode) *std.Build.Module {
            const m = bb.createModule(.{ .root_source_file = bb.path(path), .target = t, .optimize = o, .link_libc = true });
            for ([_][]const u8{ "provider", "provider-utils", "perplexity" }) |name| m.addImport(name, dep.module(name));
            return m;
        }
    }.module;

    const lab = b.addExecutable(.{ .name = "pplx-lab", .root_module = root(b, sdk, "src/lab.zig", target, optimize) });
    b.installArtifact(lab);

    const tests = b.addTest(.{ .root_module = root(b, sdk, "src/tests.zig", target, optimize) });
    b.step("test", "Run prototype tests").dependOn(&b.addRunArtifact(tests).step);
}
