//! Lets existing `ai.generateImage` callers use the durable engine unchanged.

const std = @import("std");
const provider = @import("provider");
const Engine = @import("engine.zig").Engine;
const falInput = @import("sync.zig").falInput;
const ImageModelV3 = provider.ImageModelV3;

/// `name` identifies one purchase: calling again with the same name and options
/// returns the images already paid for, even after a crash.
pub const QueueImageModel = struct {
    engine: *Engine,
    model_id: []const u8,
    name: []const u8,

    pub fn getProvider(_: *const QueueImageModel) []const u8 {
        return "fal.image";
    }

    pub fn getModelId(self: *const QueueImageModel) []const u8 {
        return self.model_id;
    }

    pub fn getMaxImagesPerCall(_: *const QueueImageModel, cb: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
        cb(ctx, 4);
    }

    pub fn doGenerate(
        self: *const QueueImageModel,
        options: provider.ImageModelV3CallOptions,
        allocator: std.mem.Allocator,
        cb: *const fn (?*anyopaque, ImageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        const images = self.generate(options, allocator) catch |err| return cb(ctx, .{ .failure = err });
        cb(ctx, .{ .success = .{
            .images = .{ .base64 = images },
            .response = .{ .timestamp = 0, .model_id = self.model_id },
        } });
    }

    fn generate(self: *const QueueImageModel, options: provider.ImageModelV3CallOptions, a: std.mem.Allocator) ![]const []const u8 {
        const e = self.engine;
        const out = (try e.run(&.{.{ .name = self.name, .model = self.model_id, .input = try falInput(a, options) }}))[0];
        if (out.state != .done) return error.GenerationNotCompleted;
        const media = out.files[1..];
        const images = try a.alloc([]const u8, media.len);
        for (media, images) |f, *img| {
            const raw = try e.dir.readFileAlloc(e.io, f.path, a, .unlimited);
            const enc = std.base64.standard.Encoder;
            img.* = enc.encode(try a.alloc(u8, enc.calcSize(raw.len)), raw);
        }
        return images;
    }
};
