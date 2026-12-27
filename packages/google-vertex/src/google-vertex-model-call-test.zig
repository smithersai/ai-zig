//! Calls the Vertex embedding and image models through their type-erased
//! interfaces with a local HTTP client, so the request bodies and result
//! conversions are compiled and checked.

const std = @import("std");
const embedding = @import("provider").embedding_model;
const image = @import("provider").image_model;
const json_value = @import("provider").json_value;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");
const vertex = @import("google-vertex-provider.zig");

const testing = std.testing;
const base_url = "https://vertex.invalid/v1";

/// Copies each request, because models free request memory before returning.
const TestHttpClient = struct {
    arena: std.heap.ArenaAllocator,
    response_body: []const u8,
    status_code: u16 = 200,
    request_count: usize = 0,
    method: ?provider_utils.HttpClient.Method = null,
    url: []const u8 = "",
    body: []const u8 = "",
    headers: []const provider_utils.HttpHeader = &.{},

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

    /// Expect exactly one header with this name, ignoring case
    fn expectHeader(self: *const Self, name: []const u8, expected: []const u8) !void {
        var found: ?[]const u8 = null;
        for (self.headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
            try testing.expect(found == null);
            found = header.value;
        }
        try testing.expectEqualStrings(expected, found orelse return error.MissingHeader);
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
        const headers = arena.alloc(provider_utils.HttpHeader, req.headers.len) catch return;
        for (headers, req.headers) |*copy, sent| {
            copy.* = .{
                .name = arena.dupe(u8, sent.name) catch return,
                .value = arena.dupe(u8, sent.value) catch return,
            };
        }
        self.headers = headers;

        // A transport can reuse the body as soon as on_response returns.
        const body = allocator.dupe(u8, self.response_body) catch return;
        on_response(ctx, .{ .status_code = self.status_code, .headers = &.{}, .body = body });
        @memset(body, 0);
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

fn embed(
    model: embedding.EmbeddingModelV3,
    result_allocator: std.mem.Allocator,
    options: embedding.EmbeddingModelCallOptions,
) !embedding.EmbeddingModelV3.EmbedResult {
    var capture = Capture(embedding.EmbeddingModelV3.EmbedResult){};
    model.doEmbed(options, result_allocator, @TypeOf(capture).onResult, &capture);
    try testing.expectEqual(@as(usize, 1), capture.calls);
    return capture.result.?;
}

fn providerOptions(allocator: std.mem.Allocator, name: []const u8, json: []const u8) !shared.SharedV3ProviderOptions {
    var options = shared.SharedV3ProviderOptions.init(allocator);
    try options.put(name, (try json_value.JsonValue.parse(allocator, json)).object);
    return options;
}

test "Vertex models send the API key, then settings headers, then call headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var client = TestHttpClient.init("{\"predictions\":[]}");
    defer client.deinit();

    var settings_headers = std.StringHashMap([]const u8).init(allocator);
    try settings_headers.put("X-Team", "settings");
    try settings_headers.put("X-Trace", "settings");
    var call_headers = std.StringHashMap([]const u8).init(allocator);
    try call_headers.put("x-trace", "call");

    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .api_key = "dummy-key",
        .base_url = base_url,
        .headers = settings_headers,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();

    var embedding_model = provider.embeddingModel("text-embedding-004");
    _ = try embed(embedding_model.asEmbeddingModel(), allocator, .{ .values = &.{"alpha"}, .headers = call_headers });
    try client.expectHeader("x-goog-api-key", "dummy-key");
    try client.expectHeader("Content-Type", "application/json");
    try client.expectHeader("X-Team", "settings");
    try client.expectHeader("X-Trace", "call");

    // A call can also replace the API key.
    try call_headers.put("X-Goog-Api-Key", "call-key");
    var image_model = provider.imageModel("imagen-3.0-generate-001");
    var capture = Capture(image.ImageModelV3.GenerateResult){};
    image_model.asImageModel().doGenerate(
        .{ .prompt = "a red fox", .headers = call_headers },
        allocator,
        @TypeOf(capture).onResult,
        &capture,
    );
    try testing.expectEqual(@as(usize, 2), client.request_count);
    try client.expectHeader("x-goog-api-key", "call-key");
    try client.expectHeader("Content-Type", "application/json");
    try client.expectHeader("X-Team", "settings");
    try client.expectHeader("X-Trace", "call");
}

test "Vertex standard mode sends the configured Authorization header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var client = TestHttpClient.init("{\"predictions\":[]}");
    defer client.deinit();
    var headers = std.StringHashMap([]const u8).init(arena.allocator());
    try headers.put("Authorization", "Bearer dummy-token");

    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .base_url = base_url,
        .headers = headers,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();
    provider.api_key = null; // Ignore GOOGLE_VERTEX_API_KEY on the machine running the tests.

    var model = provider.embeddingModel("text-embedding-004");
    _ = try embed(model.asEmbeddingModel(), arena.allocator(), .{ .values = &.{"alpha"} });
    try client.expectHeader("Authorization", "Bearer dummy-token");
    try testing.expectEqual(@as(usize, 2), client.headers.len);
}

test "Vertex embedding model sends provider options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var client = TestHttpClient.init("{\"predictions\":[]}");
    defer client.deinit();
    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .base_url = base_url,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();
    var model = provider.embeddingModel("text-embedding-004");

    _ = try embed(model.asEmbeddingModel(), allocator, .{
        .values = &.{"alpha"},
        .provider_options = try providerOptions(allocator, "vertex",
            \\{"taskType":"RETRIEVAL_DOCUMENT","title":"Letters","outputDimensionality":256,"autoTruncate":false}
        ),
    });
    try testing.expectEqualStrings(
        \\{"instances":[{"content":"alpha","task_type":"RETRIEVAL_DOCUMENT","title":"Letters"}],"parameters":{"outputDimensionality":256,"autoTruncate":false}}
    , client.body);

    const rejected = try embed(model.asEmbeddingModel(), allocator, .{
        .values = &.{"alpha"},
        .provider_options = try providerOptions(allocator, "vertex", "{\"taskType\":\"NOT_A_TASK\"}"),
    });
    try testing.expectEqual(@as(anyerror, error.InvalidProviderOptions), rejected.failure);
    try testing.expectEqual(@as(usize, 1), client.request_count);
}

test "Vertex image model sends provider options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var client = TestHttpClient.init("{\"predictions\":[]}");
    defer client.deinit();

    const generated = try generateImage(&client, allocator, .{
        .prompt = "a red fox",
        .provider_options = try providerOptions(allocator, "vertex",
            \\{"negativePrompt":"snow","personGeneration":"allow_adult","safetySetting":"block_only_high","addWatermark":false,"storageUri":"gs://bucket/out","sampleImageSize":"2K"}
        ),
    });
    try testing.expectEqualStrings(
        \\{"instances":[{"prompt":"a red fox"}],"parameters":{"sampleCount":1,"negativePrompt":"snow","personGeneration":"allow_adult","safetySetting":"block_only_high","addWatermark":false,"storageUri":"gs://bucket/out","sampleImageSize":"2K"}}
    , client.body);
    try testing.expectEqual(@as(usize, 1), generated.success.warnings.len);
    try testing.expect(std.mem.indexOf(u8, generated.success.warnings[0].other.message, "storage_uri") != null);

    _ = try generateImage(&client, allocator, .{
        .prompt = "add a hat",
        .files = &.{image.ImageModelV3File.fromBase64("image/png", "AQID")},
        .mask = image.ImageModelV3File.fromBase64("image/png", "BwgJ"),
        .provider_options = try providerOptions(allocator, "vertex",
            \\{"edit":{"mode":"EDIT_MODE_INPAINT_INSERTION","baseSteps":35,"maskDilation":0.5}}
        ),
    });
    // Setting only the dilation keeps the default mask mode.
    try testing.expect(std.mem.indexOf(u8, client.body,
        \\"maskImageConfig":{"dilation":0.5,"maskMode":"MASK_MODE_USER_PROVIDED"}
    ) != null);
    try testing.expect(std.mem.endsWith(u8, client.body,
        \\"parameters":{"sampleCount":1,"editMode":"EDIT_MODE_INPAINT_INSERTION","editConfig":{"baseSteps":35}}}
    ));
}

// Requires https://github.com/smithersai/ai-zig/pull/12. `asProvider` compiles the shared Google
// language model, which doesn't build before that change, so the test is left out without it.
const provider_interface_tests = if (@hasField(@import("google").config.GoogleGenerativeAIConfig, "api_key")) struct {
    test "Vertex models from asProvider send authenticated requests" {
        try provider_utils.provider_testing.expectConfiguredHeaders(vertex.createVertexWithSettings,
            \\{"candidates":[{"content":{"role":"model","parts":[{"text":"Hi"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1,"candidatesTokenCount":1,"totalTokenCount":2}}
        , "x-goog-api-key", "configured-key");

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var client = TestHttpClient.init("{\"predictions\":[]}");
        defer client.deinit();
        var provider = vertex.createVertexWithSettings(testing.allocator, .{
            .api_key = "dummy-key",
            .base_url = base_url,
            .http_client = client.asInterface(),
        });
        defer provider.deinit();

        const interface = provider.asProvider();
        const embedding_model = interface.embeddingModel("text-embedding-004").success;
        const image_model = interface.imageModel("imagen-3.0-generate-001").success;

        _ = try embed(embedding_model, arena.allocator(), .{ .values = &.{"alpha"} });
        try testing.expectEqualStrings(base_url ++ "/models/text-embedding-004:predict", client.url);
        try client.expectHeader("x-goog-api-key", "dummy-key");

        var capture = Capture(image.ImageModelV3.GenerateResult){};
        image_model.doGenerate(.{ .prompt = "a red fox" }, arena.allocator(), @TypeOf(capture).onResult, &capture);
        try testing.expectEqualStrings(base_url ++ "/models/imagen-3.0-generate-001:predict", client.url);
        try client.expectHeader("x-goog-api-key", "dummy-key");
    }
} else struct {};

test {
    _ = provider_interface_tests;
}

test "Vertex embeddings require exactly one prediction per input" {
    const prediction = "{\"embeddings\":{\"values\":[0.5,-1.5]}}";
    for ([_][]const u8{
        "{\"predictions\":[" ++ prediction ++ "]}",
        "{\"predictions\":[" ++ prediction ++ "," ++ prediction ++ "," ++ prediction ++ "]}",
    }) |response| {
        var client = TestHttpClient.init(response);
        defer client.deinit();
        var provider = vertex.createVertexWithSettings(testing.allocator, .{
            .base_url = base_url,
            .http_client = client.asInterface(),
        });
        defer provider.deinit();
        var model = provider.embeddingModel("text-embedding-004");
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const result = try embed(model.asEmbeddingModel(), arena.allocator(), .{
            .values = &.{ "alpha", "beta" },
        });
        try testing.expect(result == .failure);
        try testing.expectEqual(@as(anyerror, error.InvalidResponse), result.failure);
        try testing.expectEqual(@as(usize, 1), client.request_count);
    }
}

test "Vertex embedding model rejects predictions missing embedding values" {
    var client = TestHttpClient.init(
        \\{"predictions":[
        \\  {"embeddings":{"values":[0.5,-1.5]}},
        \\  {}
        \\]}
    );
    defer client.deinit();
    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .base_url = base_url,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();
    var model = provider.embeddingModel("text-embedding-004");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const result = try embed(model.asEmbeddingModel(), arena.allocator(), .{
        .values = &.{ "alpha", "beta" },
    });
    try testing.expect(result == .failure);
    try testing.expectEqual(@as(anyerror, error.InvalidResponse), result.failure);
    try testing.expectEqual(@as(usize, 1), client.request_count);
}

test "Vertex prediction models reject non-success HTTP responses before parsing" {
    var client = TestHttpClient.init("{}");
    defer client.deinit();
    var provider = vertex.createVertexWithSettings(testing.allocator, .{
        .base_url = base_url,
        .http_client = client.asInterface(),
    });
    defer provider.deinit();
    var model = provider.embeddingModel("text-embedding-004");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for ([_]u16{ 302, 401, 429, 503 }) |status| {
        client.status_code = status;
        const embedded = try embed(model.asEmbeddingModel(), arena.allocator(), .{ .values = &.{"example"} });
        try testing.expectEqual(@as(anyerror, error.HttpRequestFailed), embedded.failure);
        const generated = try generateImage(&client, arena.allocator(), .{ .prompt = "a red fox" });
        try testing.expectEqual(@as(anyerror, error.HttpRequestFailed), generated.failure);
    }
}
