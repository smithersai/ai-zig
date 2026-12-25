//! Candidate B, the best improvement on today's stack: a blocking
//! `ImageModelV3` that plugs into `ai.generateImage`. It long-polls with
//! `Prefer: wait`, then polls the prediction, then downloads the images.
const std = @import("std");
const provider = @import("provider");
const api = @import("api.zig");
const exchange = @import("transport.zig").exchange;
const ImageModelV3 = provider.ImageModelV3;

pub const StatelessModel = struct {
    cfg: api.Config,
    model_id: []const u8,
    /// Retry a create whose response was lost or was a 5xx. Without an
    /// idempotency key that can buy twice; without the retry the image is lost.
    retry_ambiguous: bool,
    prefer_wait_s: u32,

    pub fn getProvider(_: *const StatelessModel) []const u8 {
        return "replicate.image";
    }
    pub fn getModelId(self: *const StatelessModel) []const u8 {
        return self.model_id;
    }
    pub fn getMaxImagesPerCall(_: *const StatelessModel, cb: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
        cb(ctx, 1);
    }

    pub fn doGenerate(
        self: *const StatelessModel,
        options: provider.ImageModelV3CallOptions,
        a: std.mem.Allocator,
        cb: *const fn (?*anyopaque, ImageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        cb(ctx, if (self.generate(options, a)) |ok| .{ .success = ok } else |err| .{ .failure = err });
    }

    fn generate(self: *const StatelessModel, o: provider.ImageModelV3CallOptions, a: std.mem.Allocator) !ImageModelV3.GenerateSuccess {
        var input: std.json.ObjectMap = .empty;
        if (o.prompt) |p| try input.put(a, "prompt", .{ .string = p });
        if (o.seed) |s| try input.put(a, "seed", .{ .integer = s });
        if (o.n > 1) try input.put(a, "num_outputs", .{ .integer = o.n });
        if (o.size) |s| try input.put(a, "size", .{ .string = try s.format(a) });
        if (o.aspect_ratio) |r| try input.put(a, "aspect_ratio", .{ .string = try r.format(a) });

        var prediction = try self.create(a, .{ .object = input });
        const id = api.getString(prediction, "id") orelse return error.InvalidResponse;
        const url = try std.fmt.allocPrint(a, "{s}/predictions/{s}", .{ self.cfg.base_url, id });
        var polls: usize = 0;
        while (true) : (polls += 1) switch (api.phase(prediction)) {
            .failed => return error.PredictionFailed,
            .succeeded => break,
            .running => {
                if (polls == 240) return error.PredictionTimedOut;
                api.sleepMs(self.cfg.io, 500);
                prediction = try std.json.parseFromSliceLeaky(std.json.Value, a, try self.read(a, try api.getRequest(a, self.cfg, url)), .{});
            },
        };
        const urls = try api.outputUrls(a, prediction);
        if (urls.len == 0) return error.NoOutput;
        const images = try a.alloc([]const u8, urls.len);
        for (urls, images) |u, *image| {
            const raw = try self.read(a, api.downloadRequest(self.cfg, u));
            const encoder = std.base64.standard.Encoder;
            image.* = encoder.encode(try a.alloc(u8, encoder.calcSize(raw.len)), raw);
        }
        return .{ .images = .{ .base64 = images }, .response = .{ .timestamp = api.nowMs(self.cfg.io), .model_id = self.model_id } };
    }

    fn create(self: *const StatelessModel, a: std.mem.Allocator, input: std.json.Value) !std.json.Value {
        var attempt: u6 = 0;
        while (true) : (attempt += 1) {
            var wait: u64 = @as(u64, 200) << attempt;
            switch (exchange(self.cfg.http, a, try api.createRequest(a, self.cfg, self.model_id, input, self.prefer_wait_s))) {
                .http => |r| {
                    if (r.status < 300) return std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{});
                    if (r.status != 429 and !(r.status >= 500 and self.retry_ambiguous)) return error.CreateRejected;
                    wait = r.retry_after_ms orelse wait;
                },
                .lost => if (!self.retry_ambiguous) return error.CreateResponseLost,
            }
            if (attempt == 7) return error.CreateFailed;
            api.sleepMs(self.cfg.io, wait);
        }
    }

    /// Reads cost nothing, so they always retry.
    fn read(self: *const StatelessModel, a: std.mem.Allocator, req: anytype) ![]const u8 {
        var attempt: u6 = 0;
        while (true) : (attempt += 1) {
            switch (exchange(self.cfg.http, a, req)) {
                .http => |r| {
                    if (r.status == 200) return r.body;
                    if (r.status != 429 and r.status < 500) return error.ReadRejected;
                },
                .lost => {},
            }
            if (attempt == 6) return error.ReadFailed;
            api.sleepMs(self.cfg.io, @as(u64, 100) << attempt);
        }
    }
};
