//! The best version of today's stack: the blocking `fal.run` endpoint driven
//! through the repository's own `HttpClient`, shaped like its OpenAI image model
//! (whole response in memory, base64 images) and usable from `ai.generateImage`.

const std = @import("std");
const provider = @import("provider");
const utils = @import("provider-utils");
const Allocator = std.mem.Allocator;
const ImageModelV3 = provider.ImageModelV3;

pub const Reply = struct { status: u16, body: []const u8 };

const Sink = struct {
    allocator: Allocator,
    reply: anyerror!Reply = error.NoResponse,

    fn onResponse(ctx: ?*anyopaque, r: utils.HttpClient.Response) void {
        const s: *Sink = @ptrCast(@alignCast(ctx.?));
        s.reply = if (s.allocator.dupe(u8, r.body)) |b| .{ .status = r.status_code, .body = b } else |err| err;
    }

    fn onError(ctx: ?*anyopaque, _: utils.HttpClient.HttpError) void {
        const s: *Sink = @ptrCast(@alignCast(ctx.?));
        s.reply = error.RequestFailed;
    }
};

pub const SyncImageModel = struct {
    http: utils.HttpClient,
    base_url: []const u8 = "https://fal.run",
    api_key: []const u8,
    model_id: []const u8,

    pub fn getProvider(_: *const SyncImageModel) []const u8 {
        return "fal.image";
    }

    pub fn getModelId(self: *const SyncImageModel) []const u8 {
        return self.model_id;
    }

    pub fn getMaxImagesPerCall(_: *const SyncImageModel, cb: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
        cb(ctx, 4);
    }

    pub fn doGenerate(
        self: *const SyncImageModel,
        options: provider.ImageModelV3CallOptions,
        allocator: Allocator,
        cb: *const fn (?*anyopaque, ImageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        const images = self.generate(options, allocator) catch |err| return cb(ctx, .{ .failure = err });
        cb(ctx, .{ .success = .{
            .images = .{ .base64 = images },
            .response = .{ .timestamp = 0, .model_id = self.model_id },
        } });
    }

    fn generate(self: *const SyncImageModel, options: provider.ImageModelV3CallOptions, a: Allocator) ![]const []const u8 {
        return self.generateRaw(try falInput(a, options), a);
    }

    /// `a` should be an arena; intermediate buffers are left for it to reclaim.
    pub fn generateRaw(self: *const SyncImageModel, input: []const u8, a: Allocator) ![]const []const u8 {
        const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ self.base_url, self.model_id });
        const auth = try std.fmt.allocPrint(a, "Key {s}", .{self.api_key});
        const reply = try self.send(a, .{ .method = .POST, .url = url, .body = input, .headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth },
        } });
        const Doc = struct { images: []const struct { url: []const u8 } };
        const doc = try std.json.parseFromSliceLeaky(Doc, a, reply, .{ .ignore_unknown_fields = true });
        const out = try a.alloc([]const u8, doc.images.len);
        for (doc.images, out) |img, *o| {
            const raw = try self.send(a, .{ .method = .GET, .url = img.url, .headers = &.{} });
            const enc = std.base64.standard.Encoder;
            o.* = enc.encode(try a.alloc(u8, enc.calcSize(raw.len)), raw);
        }
        return out;
    }

    fn send(self: *const SyncImageModel, a: Allocator, req: utils.HttpClient.Request) ![]const u8 {
        var sink: Sink = .{ .allocator = a };
        self.http.request(req, a, Sink.onResponse, Sink.onError, &sink);
        const reply = try sink.reply;
        if (reply.status < 200 or reply.status >= 300) return error.BadStatus;
        return reply.body;
    }
};

/// Maps the SDK's image options onto fal's common image input fields.
pub fn falInput(a: Allocator, o: provider.ImageModelV3CallOptions) ![]const u8 {
    if (o.files != null or o.mask != null or o.aspect_ratio != null) return error.UnsupportedOption;
    const Size = struct { width: u32, height: u32 };
    return std.json.Stringify.valueAlloc(a, .{
        .prompt = o.prompt,
        .num_images = o.n,
        .image_size = if (o.size) |s| Size{ .width = s.width, .height = s.height } else null,
        .seed = o.seed,
    }, .{ .emit_null_optional_fields = false });
}
