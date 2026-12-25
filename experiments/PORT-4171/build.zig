//! PORT-4171: streaming with early tool dispatch for the Fireworks provider.
//! Standalone experiment; nothing in packages/ is modified.
//!
//!   zig build test                          unit, fault and differential tests
//!   zig build -Doptimize=ReleaseFast        builds zig-out/bin/bench
//!   zig-out/bin/bench cpu                   decoder cost, no network
//!   python3 -I mock_server.py 18471 &       loopback-only synthetic provider
//!   zig-out/bin/bench e2e 18471             user-visible latency
//!   zig-out/bin/bench faults 18471          adverse conditions over real HTTP
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zig_ai_sdk", .{ .target = target, .optimize = optimize });
    const names = [_][]const u8{ "provider", "provider-utils", "openai-compatible", "fireworks", "ai" };

    const tests_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const bench_mod = b.createModule(.{ .root_source_file = b.path("src/bench.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for (names) |name| {
        tests_mod.addImport(name, sdk.module(name));
        bench_mod.addImport(name, sdk.module(name));
    }
    const tests = b.addTest(.{ .root_module = tests_mod });
    b.step("test", "Run the experiment's tests").dependOn(&b.addRunArtifact(tests).step);
    b.installArtifact(b.addExecutable(.{ .name = "bench", .root_module = bench_mod }));
}
