const std = @import("std");
const testing = std.testing;
const sdk = @import("provider");
const utils = @import("provider-utils");
const compatible = @import("index.zig");

const Chat = sdk.LanguageModelV3;
const Embed = sdk.embedding_model.EmbeddingModelV3;
const Config = compatible.OpenAICompatibleConfig;

fn capture(comptime T: type) *const fn (?*anyopaque, T) void {
    return struct {
        fn save(ctx: ?*anyopaque, result: T) void {
            const dest: *?T = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(dest.* == null);
            dest.* = result;
        }
    }.save;
}

test "chat returns provider text, tool calls, usage and response metadata" {
    var mock = utils.MockHttpClient.init(testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"id":"resp-1","model":"served","object":"chat.completion","choices":[
        \\{"finish_reason":"tool_calls","message":{"role":"assistant","content":"Hi!",
        \\"tool_calls":[{"id":"tc","type":"function","function":{"name":"clock","arguments":"{}"}}]}}],
        \\"usage":{"prompt_tokens":7,"completion_tokens":4}}
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = compatible.OpenAICompatibleChatLanguageModel.init(testing.allocator, "requested", .{
        .base_url = "https://fixture.invalid/v1",
        .http_client = mock.asInterface(),
    });
    var result: ?Chat.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{sdk.language_model.systemMessage("hello")} }, arena.allocator(), capture(Chat.GenerateResult), &result);
    try testing.expectEqual(1, mock.requestCount());
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqual(2, reply.content.len);
    try testing.expectEqualStrings("Hi!", reply.content[0].text.text);
    try testing.expectEqualStrings("clock", reply.content[1].tool_call.tool_name);
    try testing.expectEqualStrings("{}", reply.content[1].tool_call.input);
    try testing.expectEqual(.tool_calls, reply.finish_reason);
    try testing.expectEqual(11, reply.usage.totalTokens());
    try testing.expectEqualStrings("resp-1", reply.response.?.metadata.id.?);
    try testing.expectEqualStrings("served", reply.response.?.metadata.model_id.?);
}

test "chat fails on invalid data, transport and HTTP errors" {
    var mock = utils.MockHttpClient.init(testing.allocator);
    defer mock.deinit();
    var model = compatible.OpenAICompatibleChatLanguageModel.init(testing.allocator, "test", .{ .base_url = "https://fixture.invalid" });
    var result: ?Chat.GenerateResult = null;
    var diag: sdk.ErrorDiagnostic = .{};
    const options: sdk.LanguageModelV3CallOptions = .{ .prompt = &.{}, .error_diagnostic = &diag };
    model.doGenerate(options, testing.allocator, capture(Chat.GenerateResult), &result);
    try testing.expect(result.? == .failure);
    try testing.expectEqual(error.NoHttpClient, result.?.failure);
    model.config.http_client = mock.asInterface();
    for ([_][]const u8{ "invalid", "{}", "{\"choices\":[]}", "{\"choices\":[{\"message\":{}}]}" }) |body| {
        result = null;
        mock.setResponse(.{ .body = body });
        model.doGenerate(options, testing.allocator, capture(Chat.GenerateResult), &result);
        try testing.expect(result.? == .failure);
        try testing.expectEqual(error.InvalidResponse, result.?.failure);
    }
    result = null;
    mock.setError(.{ .kind = .timeout, .message = "timed out" });
    model.doGenerate(options, testing.allocator, capture(Chat.GenerateResult), &result);
    try testing.expect(result.? == .failure);
    try testing.expectEqual(error.ApiCallError, result.?.failure);
    try testing.expectEqual(.timeout, diag.kind);
    result = null;
    mock.setError(.{ .kind = .aborted, .message = "stopped", .status_code = 503 });
    model.doGenerate(options, testing.allocator, capture(Chat.GenerateResult), &result);
    try testing.expectEqual(error.ApiCallError, result.?.failure);
    try testing.expect(!diag.is_retryable);
    try testing.expect(diag.status_code == null);
    result = null;
    mock.setResponse(.{ .status_code = 429, .body = "{\"error\":{\"message\":\"slow down\"}}" });
    model.doGenerate(options, testing.allocator, capture(Chat.GenerateResult), &result);
    try testing.expect(result.? == .failure);
    try testing.expectEqual(error.ApiCallError, result.?.failure);
    try testing.expectEqual(.rate_limit, diag.kind);
    try testing.expectEqualStrings("slow down", diag.message().?);
}

test "empty embedding batches return no vectors or usage without transport" {
    var mock = utils.MockHttpClient.init(testing.allocator);
    defer mock.deinit();
    var model = compatible.OpenAICompatibleEmbeddingModel.init(testing.allocator, "vec", .{
        .base_url = "https://fixture.invalid",
        .http_client = mock.asInterface(),
    });
    var result: ?Embed.EmbedResult = null;
    model.asEmbeddingModel().doEmbed(.{ .values = &.{} }, testing.allocator, capture(Embed.EmbedResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqual(0, mock.requestCount());
    try testing.expectEqual(0, reply.embeddings.len);
    try testing.expect(reply.usage == null);
}

test "embeddings preserve input order, actual dimensions and token count" {
    var mock = utils.MockHttpClient.init(testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"data":[{"index":1,"embedding":[-0.5,1.0]},{"index":0,"embedding":[1.0,0.25]}],"usage":{"prompt_tokens":9}}
    });
    var model = compatible.OpenAICompatibleEmbeddingModel.init(testing.allocator, "vec", .{
        .base_url = "https://fixture.invalid",
        .http_client = mock.asInterface(),
    });
    var result: ?Embed.EmbedResult = null;
    model.asEmbeddingModel().doEmbed(.{ .values = &.{ "a", "b" } }, testing.allocator, capture(Embed.EmbedResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    defer {
        for (reply.embeddings) |vec| testing.allocator.free(vec);
        testing.allocator.free(reply.embeddings);
    }
    try testing.expectEqual(1, mock.requestCount());
    try testing.expectEqualSlices(f32, &.{ 1, 0.25 }, reply.embeddings[0]);
    try testing.expectEqualSlices(f32, &.{ -0.5, 1 }, reply.embeddings[1]);
    try testing.expectEqual(9, reply.usage.?.tokens);
}

test "embeddings reject failed requests and malformed vectors" {
    var mock = utils.MockHttpClient.init(testing.allocator);
    defer mock.deinit();
    var model = compatible.OpenAICompatibleEmbeddingModel.init(testing.allocator, "vec", .{
        .base_url = "https://fixture.invalid",
        .http_client = mock.asInterface(),
    });
    var result: ?Embed.EmbedResult = null;
    mock.setResponse(.{ .status_code = 500 });
    model.doEmbed(.{ .values = &.{"a"} }, testing.allocator, capture(Embed.EmbedResult), &result);
    try testing.expect(result.? == .failure);
    try testing.expectEqual(error.ApiCallError, result.?.failure);
    for ([_][]const u8{
        "{\"data\":[]}",
        "{\"data\":[{\"index\":1,\"embedding\":[1]},{\"index\":1,\"embedding\":[2]}]}",
        "{\"data\":[{\"index\":0,\"embedding\":[1]},{\"index\":2,\"embedding\":[2]}]}",
        "{\"data\":[{\"index\":0,\"embedding\":[]},{\"index\":1,\"embedding\":[]}]}",
        "{\"data\":[{\"index\":0,\"embedding\":[1]},{\"index\":1,\"embedding\":[1,2]}]}",
        "{\"data\":[{\"index\":0,\"embedding\":[1]},{\"index\":1,\"embedding\":[1e400]}]}",
    }) |body| {
        result = null;
        mock.setResponse(.{ .body = body });
        model.doEmbed(.{ .values = &.{ "a", "b" } }, testing.allocator, capture(Embed.EmbedResult), &result);
        try testing.expect(result.? == .failure);
        try testing.expectEqual(error.InvalidResponse, result.?.failure);
    }
}

test "unsupported streaming reports exactly one error without a false finish" {
    const Stream = struct {
        fn part(_: ?*anyopaque, _: sdk.LanguageModelV3StreamPart) void {
            unreachable;
        }
        fn done(_: ?*anyopaque, _: ?Chat.StreamCompleteInfo) void {
            unreachable;
        }
    };
    var model = compatible.OpenAICompatibleChatLanguageModel.init(testing.allocator, "test", .{ .base_url = "https://fixture.invalid" });
    var failure: ?anyerror = null;
    model.asLanguageModel().doStream(.{ .prompt = &.{} }, testing.allocator, .{
        .on_part = Stream.part,
        .on_error = capture(anyerror),
        .on_complete = Stream.done,
        .ctx = &failure,
    });
    try testing.expectEqual(error.UnsupportedStreaming, failure.?);
}

// Inspect request slices inside the transport callback, before the model
// releases its request arena. Return a short-lived response on the stack.
const Fixture = struct {
    const Client = utils.HttpClient;
    calls: usize = 0,
    checked: anyerror!void = error.MissingRequest,
    const vtable: Client.VTable = .{ .request = send, .requestStreaming = noStream, .cancel = null };

    fn headers(_: *const Config, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
        var map = std.StringHashMap([]const u8).init(allocator);
        try map.put("X-Mode", "default");
        return map;
    }

    fn check(req: Client.Request, allocator: std.mem.Allocator) !void {
        try testing.expectEqual(.POST, req.method);
        try testing.expectEqual(2, req.headers.len);
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-mode")) {
                try testing.expectEqualStrings("override", h.value);
            } else {
                try testing.expect(std.ascii.eqlIgnoreCase(h.name, "content-type"));
                try testing.expectEqualStrings("application/json", h.value);
            }
        }
        const json = try std.json.parseFromSliceLeaky(std.json.Value, allocator, req.body.?, .{});
        try testing.expectEqualStrings("m1", json.object.get("model").?.string);
        if (std.mem.endsWith(u8, req.url, "/embeddings")) {
            try testing.expectEqualStrings("https://fixture.invalid/v1/embeddings", req.url);
            try testing.expectEqualStrings("hello", json.object.get("input").?.array.items[0].string);
        } else {
            try testing.expectEqualStrings("https://fixture.invalid/v1/chat/completions", req.url);
            const message = json.object.get("messages").?.array.items[0].object;
            try testing.expectEqualStrings("system", message.get("role").?.string);
            try testing.expectEqualStrings("hello", message.get("content").?.string);
        }
    }

    fn send(impl: *anyopaque, req: Client.Request, allocator: std.mem.Allocator, receive: *const fn (?*anyopaque, Client.Response) void, _: *const fn (?*anyopaque, Client.HttpError) void, ctx: ?*anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(impl));
        self.calls += 1;
        self.checked = check(req, allocator);
        var json = "{\"choices\":[{\"message\":{\"content\":\"reply\"}}],\"data\":[{\"index\":0,\"embedding\":[42]}]}".*;
        receive(ctx, .{ .status_code = 200, .headers = &.{}, .body = &json });
        @memset(&json, 0);
    }

    fn noStream(_: *anyopaque, _: Client.Request, _: std.mem.Allocator, _: Client.StreamCallbacks) void {
        unreachable;
    }
};

test "chat and embedding send JSON with per-call headers and own borrowed response data" {
    var fixture: Fixture = .{};
    const config: Config = .{
        .base_url = "https://fixture.invalid/v1",
        .headers_fn = Fixture.headers,
        .http_client = .{ .impl = &fixture, .vtable = &Fixture.vtable },
    };
    var extra = std.StringHashMap([]const u8).init(testing.allocator);
    defer extra.deinit();
    try extra.put("x-mode", "override");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var chat = compatible.OpenAICompatibleChatLanguageModel.init(testing.allocator, "m1", config);
    var reply: ?Chat.GenerateResult = null;
    chat.doGenerate(.{ .headers = extra, .prompt = &.{sdk.language_model.systemMessage("hello")} }, arena.allocator(), capture(Chat.GenerateResult), &reply);
    try fixture.checked;
    try testing.expect(reply.? == .success);
    try testing.expectEqualStrings("reply", reply.?.success.content[0].text.text);

    var model = compatible.OpenAICompatibleEmbeddingModel.init(testing.allocator, "m1", config);
    var embeddings: ?Embed.EmbedResult = null;
    model.doEmbed(.{ .values = &.{"hello"}, .headers = extra }, arena.allocator(), capture(Embed.EmbedResult), &embeddings);
    try fixture.checked;
    try testing.expectEqual(2, fixture.calls);
    try testing.expect(embeddings.? == .success);
    try testing.expectEqualSlices(f32, &.{42}, embeddings.?.success.embeddings[0]);
}

test "custom header callback controls authentication and accepts config overrides" {
    var fixture: Fixture = .{};
    var defaults = std.StringHashMap([]const u8).init(testing.allocator);
    defer defaults.deinit();
    try defaults.put("X-MODE", "override");
    var chat = compatible.OpenAICompatibleChatLanguageModel.init(testing.allocator, "m1", .{
        .base_url = "https://fixture.invalid/v1",
        .headers_fn = Fixture.headers,
        .api_key = "handled-by-callback",
        .headers = defaults,
        .http_client = .{ .impl = &fixture, .vtable = &Fixture.vtable },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var reply: ?Chat.GenerateResult = null;
    chat.doGenerate(.{ .prompt = &.{sdk.language_model.systemMessage("hello")} }, arena.allocator(), capture(Chat.GenerateResult), &reply);
    try fixture.checked;
    try testing.expect(reply.? == .success);
}

test "direct chat and embedding honor configured headers before per-call overrides" {
    var mock = utils.MockHttpClient.init(testing.allocator);
    defer mock.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var defaults = std.StringHashMap([]const u8).init(allocator);
    try defaults.put("X-Team", "docs");
    const config: Config = .{
        .base_url = "https://fixture.invalid/v1",
        .api_key = "fixture-key",
        .headers = defaults,
        .http_client = mock.asInterface(),
    };

    mock.setResponse(.{ .body =
        \\{"choices":[{"message":{"content":"ok"}}]}
    });
    var chat = compatible.OpenAICompatibleChatLanguageModel.init(allocator, "chat", config);
    var reply: ?Chat.GenerateResult = null;
    chat.doGenerate(.{ .prompt = &.{sdk.language_model.systemMessage("hello")} }, allocator, capture(Chat.GenerateResult), &reply);
    try testing.expect(reply.? == .success);
    const first = mock.lastRequest().?;
    try testing.expectEqualStrings("Bearer fixture-key", first.header("Authorization") orelse return error.MissingAuthorization);
    try testing.expectEqualStrings("docs", first.header("X-Team") orelse return error.MissingTeam);

    var extra = std.StringHashMap([]const u8).init(allocator);
    try extra.put("x-team", "search");
    mock.setResponse(.{ .body =
        \\{"data":[{"index":0,"embedding":[1]}]}
    });
    var model = compatible.OpenAICompatibleEmbeddingModel.init(allocator, "vec", config);
    var result: ?Embed.EmbedResult = null;
    model.doEmbed(.{ .values = &.{"hello"}, .headers = extra }, allocator, capture(Embed.EmbedResult), &result);
    try testing.expect(result.? == .success);
    const second = mock.lastRequest().?;
    try testing.expectEqualStrings("Bearer fixture-key", second.header("Authorization") orelse return error.MissingAuthorization);
    try testing.expectEqualStrings("search", second.header("X-Team") orelse return error.MissingTeam);
    try testing.expectEqual(3, second.headers.len);
}
