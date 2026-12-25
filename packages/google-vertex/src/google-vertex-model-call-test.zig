//! Calls the Vertex embedding and image models through their type-erased
//! interfaces with a local HTTP client, so the request bodies and result
//! conversions are compiled and checked.

const std = @import("std");
const embedding = @import("provider").embedding_model;
const image = @import("provider").image_model;
const provider_utils = @import("provider-utils");
const vertex = @import("google-vertex-provider.zig");

const testing = std.testing;
const base_url = "https://vertex.invalid/v1";

/// Copies each request, because models free request memory before returning.
const TestHttpClient = struct {
    arena: std.heap.ArenaAllocator,
    response_body: []const u8,
    request_count: usize = 0,
    method: ?provider_utils.HttpClient.Method = null,
    url: []const u8 = "",
    body: []const u8 = "",

    const Self = @This();

    fn init(response_body: []const u8) Self {
        return .{
            .arena = std.heap.ArenaAllocator.init(testing.allocator),
            .response_body = response_body,
        };
    }

    fn deinit(self: *Self) void {
        self.arena.deinit();
    }

    fn asInterface(self: *Self) provider_utils.HttpClient {
        return .{ .vtable = &vtable, .impl = self };
    }

    const vtable = provider_utils.HttpClient.VTable{
        .request = request,
        .requestStreaming = requestStreaming,
        .cancel = null,
    };

    fn request(
        impl: *anyopaque,
        req: provider_utils.HttpClient.Request,
        allocator: std.mem.Allocator,
        on_response: *const fn (?*anyopaque, provider_utils.HttpClient.Response) void,
        _: *const fn (?*anyopaque, provider_utils.HttpClient.HttpError) void,
        ctx: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        const arena = self.arena.allocator();
        self.request_count += 1;
        self.method = req.method;
        self.url = arena.dupe(u8, req.url) catch return;
        self.body = arena.dupe(u8, req.body orelse "") catch return;

        // The response lives only as long as the request, as with a real client.
        const body = allocator.dupe(u8, self.response_body) catch return;
        on_response(ctx, .{ .status_code = 200, .headers = &.{}, .body = body });
    }

    fn requestStreaming(
        _: *anyopaque,
        _: provider_utils.HttpClient.Request,
        _: std.mem.Allocator,
        _: provider_utils.HttpClient.StreamCallbacks,
    ) void {
        unreachable;
    }
};

fn Capture(comptime Result: type) type {
    return struct {
        result: ?Result = null,
        calls: usize = 0,

        fn onResult(ctx: ?*anyopaque, result: Result) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.result = result;
            self.calls += 1;
        }
    };
}

fn generateImage(
    client: *TestHttpClient,
    result_allocator: std.mem.Allocator,
    options: image.ImageModelV3CallOptions,
) !image.ImageModelV3.GenerateResult {
    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .base_url = base_url,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();
    var model = provider.imageModel("imagen-3.0-generate-001");

    var capture = Capture(image.ImageModelV3.GenerateResult){};
    model.asImageModel().doGenerate(options, result_allocator, @TypeOf(capture).onResult, &capture);
    try testing.expectEqual(@as(usize, 1), capture.calls);
    return capture.result.?;
}

test "Vertex embedding model embeds values through EmbeddingModelV3" {
    var client = TestHttpClient.init(
        \\{"predictions":[
        \\  {"embeddings":{"values":[0.5,-1.5],"statistics":{"truncated":false,"token_count":3}}},
        \\  {"embeddings":{"values":[2.0,0.25],"statistics":{"truncated":false,"token_count":4}}}
        \\]}
    );
    defer client.deinit();
    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .base_url = base_url,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();
    var model = provider.embeddingModel("text-embedding-004");

    var results = std.heap.ArenaAllocator.init(testing.allocator);
    defer results.deinit();
    var capture = Capture(embedding.EmbeddingModelV3.EmbedResult){};
    model.asEmbeddingModel().doEmbed(
        .{ .values = &.{ "alpha", "beta" } },
        results.allocator(),
        @TypeOf(capture).onResult,
        &capture,
    );

    try testing.expectEqual(@as(usize, 1), capture.calls);
    const success = switch (capture.result.?) {
        .success => |value| value,
        .failure => |err| return err,
    };
    try testing.expectEqual(@as(usize, 2), success.embeddings.len);
    try testing.expectEqualSlices(f32, &.{ 0.5, -1.5 }, success.embeddings[0]);
    try testing.expectEqualSlices(f32, &.{ 2.0, 0.25 }, success.embeddings[1]);
    try testing.expectEqual(@as(u64, 7), success.usage.?.tokens);

    try testing.expectEqual(provider_utils.HttpClient.Method.POST, client.method.?);
    try testing.expectEqualStrings(base_url ++ "/models/text-embedding-004:predict", client.url);
    try testing.expectEqualStrings(
        \\{"instances":[{"content":"alpha"},{"content":"beta"}]}
    , client.body);
}

test "Vertex image model generates images through ImageModelV3" {
    var client = TestHttpClient.init(
        \\{"predictions":[
        \\  {"bytesBase64Encoded":"aW1hZ2Ux","mimeType":"image/png"},
        \\  {"bytesBase64Encoded":"aW1hZ2Uy","mimeType":"image/png"}
        \\]}
    );
    defer client.deinit();
    var results = std.heap.ArenaAllocator.init(testing.allocator);
    defer results.deinit();

    const result = try generateImage(&client, results.allocator(), .{
        .prompt = "a red fox",
        .n = 2,
        .size = .{ .width = 1024, .height = 1024 },
        .aspect_ratio = .{ .width = 16, .height = 9 },
        .seed = 42,
    });
    const success = switch (result) {
        .success => |value| value,
        .failure => |err| return err,
    };
    try testing.expectEqual(@as(usize, 2), success.images.base64.len);
    try testing.expectEqualStrings("aW1hZ2Ux", success.images.base64[0]);
    try testing.expectEqualStrings("aW1hZ2Uy", success.images.base64[1]);
    try testing.expectEqualStrings("imagen-3.0-generate-001", success.response.model_id);

    // Warnings are read after doGenerate returned and freed its request memory.
    try testing.expectEqual(@as(usize, 1), success.warnings.len);
    try testing.expectEqualStrings("size", success.warnings[0].unsupported.feature);

    try testing.expectEqual(provider_utils.HttpClient.Method.POST, client.method.?);
    try testing.expectEqualStrings(base_url ++ "/models/imagen-3.0-generate-001:predict", client.url);
    try testing.expectEqualStrings(
        \\{"instances":[{"prompt":"a red fox"}],"parameters":{"sampleCount":2,"aspectRatio":"16:9","seed":42}}
    , client.body);
}

test "Vertex image model sends base64 and binary reference images and masks" {
    var client = TestHttpClient.init(
        \\{"predictions":[{"bytesBase64Encoded":"ZWRpdGVk","mimeType":"image/png"}]}
    );
    defer client.deinit();
    var results = std.heap.ArenaAllocator.init(testing.allocator);
    defer results.deinit();

    const result = try generateImage(&client, results.allocator(), .{
        .prompt = "add a hat",
        .files = &.{
            image.ImageModelV3File.fromBase64("image/png", "AQID"),
            image.ImageModelV3File.fromBinary("image/png", &.{ 4, 5, 6 }),
        },
        .mask = image.ImageModelV3File.fromBinary("image/png", &.{ 7, 8, 9 }),
    });
    const success = switch (result) {
        .success => |value| value,
        .failure => |err| return err,
    };
    try testing.expectEqual(@as(usize, 1), success.images.base64.len);
    try testing.expectEqualStrings("ZWRpdGVk", success.images.base64[0]);
    try testing.expectEqual(@as(usize, 0), success.warnings.len);

    try testing.expectEqualStrings("{\"instances\":[{\"prompt\":\"add a hat\",\"referenceImages\":[" ++
        "{\"referenceType\":\"REFERENCE_TYPE_RAW\",\"referenceId\":1,\"referenceImage\":{\"bytesBase64Encoded\":\"AQID\"}}," ++
        "{\"referenceType\":\"REFERENCE_TYPE_RAW\",\"referenceId\":2,\"referenceImage\":{\"bytesBase64Encoded\":\"BAUG\"}}," ++
        "{\"referenceType\":\"REFERENCE_TYPE_MASK\",\"referenceId\":3,\"referenceImage\":{\"bytesBase64Encoded\":\"BwgJ\"}," ++
        "\"maskImageConfig\":{\"maskMode\":\"MASK_MODE_USER_PROVIDED\"}}" ++
        "]}],\"parameters\":{\"sampleCount\":1}}", client.body);
}

test "Vertex image model omits a missing prompt" {
    var client = TestHttpClient.init("{\"predictions\":[]}");
    defer client.deinit();
    var results = std.heap.ArenaAllocator.init(testing.allocator);
    defer results.deinit();

    const result = try generateImage(&client, results.allocator(), .{
        .files = &.{image.ImageModelV3File.fromBase64("image/png", "AQID")},
    });
    try testing.expect(result == .success);
    try testing.expectEqualStrings("{\"instances\":[{\"referenceImages\":[" ++
        "{\"referenceType\":\"REFERENCE_TYPE_RAW\",\"referenceId\":1,\"referenceImage\":{\"bytesBase64Encoded\":\"AQID\"}}" ++
        "]}],\"parameters\":{\"sampleCount\":1}}", client.body);
}

test "Vertex image model rejects URL references before sending a request" {
    const url_file = image.ImageModelV3File.fromUrl("https://images.invalid/cat.png");
    const inline_file = image.ImageModelV3File.fromBase64("image/png", "AQID");
    const cases = [_]image.ImageModelV3CallOptions{
        .{ .prompt = "add a hat", .files = &.{url_file} },
        .{ .prompt = "add a hat", .files = &.{inline_file}, .mask = url_file },
    };
    for (cases) |options| {
        var client = TestHttpClient.init("{}");
        defer client.deinit();
        const result = try generateImage(&client, testing.allocator, options);
        try testing.expectEqual(@as(anyerror, error.UnsupportedImageUrl), result.failure);
        try testing.expectEqual(@as(usize, 0), client.request_count);
    }
}
