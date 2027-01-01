//! PORT-4149: Cohere package as a grounded, in-process retrieval engine.
//!
//!   zig build test                                   unit tests and negative controls
//!   zig build -Doptimize=ReleaseFast                 build bench and demo into zig-out/bin
//!   zig-out/bin/bench wire                           embed response size and decode time
//!   zig-out/bin/bench search <docs> <rank> <file>    recall and latency vs exact float search
//!   zig-out/bin/bench open <file>                    cold open of a saved index
//!   node mock_server.mjs 8149 &                      local fixture server, no provider calls
//!   zig-out/bin/demo http://127.0.0.1:8149 <docs>    end-to-end slice and failure controls
//!   zig build original-{chat,embed,rerank}           the current package on the same job
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = "../../packages/";

    const provider = b.createModule(.{ .root_source_file = b.path(root ++ "provider/src/index.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const utils = b.createModule(.{ .root_source_file = b.path(root ++ "provider-utils/src/index.zig"), .target = target, .optimize = optimize });
    utils.addImport("provider", provider);
    const ai = b.createModule(.{ .root_source_file = b.path(root ++ "ai/src/index.zig"), .target = target, .optimize = optimize });
    ai.addImport("provider", provider);
    ai.addImport("provider-utils", utils);
    const cohere = b.createModule(.{ .root_source_file = b.path(root ++ "cohere/src/index.zig"), .target = target, .optimize = optimize });
    cohere.addImport("provider", provider);
    cohere.addImport("provider-utils", utils);

    const engine = b.createModule(.{ .root_source_file = b.path("src/engine.zig"), .target = target, .optimize = optimize });
    engine.addImport("provider-utils", utils);
    const tests = b.addTest(.{ .root_module = engine });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    for ([_][]const u8{ "bench", "demo" }) |name| {
        const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        }) });
        exe.root_module.addImport("provider-utils", utils);
        exe.root_module.addImport("ai", ai);
        exe.root_module.addImport("cohere", cohere);
        b.installArtifact(exe);
    }

    for ([_][]const u8{ "chat", "embed", "rerank" }) |job| {
        const options = b.addOptions();
        options.addOption([]const u8, "job", job);
        const probe = b.addExecutable(.{ .name = b.fmt("original-{s}", .{job}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/original.zig"),
            .target = target,
            .optimize = optimize,
        }) });
        probe.root_module.addImport("cohere", cohere);
        probe.root_module.addOptions("options", options);
        b.step(b.fmt("original-{s}", .{job}), "Use the current package for this job").dependOn(&b.addRunArtifact(probe).step);
    }
}
