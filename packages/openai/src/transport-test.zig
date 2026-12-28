const std = @import("std");
const testing = std.testing;
const sdk = @import("provider");
const Client = @import("provider-utils").HttpClient;
const openai = @import("index.zig");

/// Transport whose response is only valid during the callback, like
/// StdHttpClient. MockHttpClient returns static memory and hides misuse.
const BorrowedClient = struct {
    status: u16 = 200,
    body: []const u8,
    calls: usize = 0,
    transport_error: bool = false,
    // Keep storage alive so a late read fails deterministically without dangling pointers.
    buffer: [2048]u8 = undefined,
    /// Bytes per chunk of a streamed body
    read_size: usize = 7,
    /// Keeps a copy of the last request when set
    log: ?std.mem.Allocator = null,
    sent_body: []const u8 = "",
    sent_headers: []const Client.Header = &.{},

    const vtable: Client.VTable = .{ .request = send, .requestStreaming = stream, .cancel = null };

    fn config(self: *BorrowedClient) openai.OpenAIConfig {
        return .{
            .provider = "openai.test",
            .base_url = "https://fixture.invalid/v1",
            .headers_fn = noHeaders,
            .http_client = .{ .impl = self, .vtable = &vtable },
        };
    }

    fn noHeaders(_: *const openai.OpenAIConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
        return std.StringHashMap([]const u8).init(allocator);
    }

    fn send(impl: *anyopaque, request: Client.Request, _: std.mem.Allocator, receive: *const fn (?*anyopaque, Client.Response) void, fail: *const fn (?*anyopaque, Client.HttpError) void, ctx: ?*anyopaque) void {
        const self: *BorrowedClient = @ptrCast(@alignCast(impl));
        self.record(request);
        const body = self.buffer[0..self.body.len];
        @memcpy(body, self.body);
        if (self.transport_error) {
            fail(ctx, .{ .kind = .timeout, .message = body });
        } else {
            receive(ctx, .{ .status_code = self.status, .headers = &.{}, .body = body });
        }
        @memset(body, 0);
    }

    /// Deliver the body in small reads that share one buffer, like a socket reader
    fn stream(impl: *anyopaque, request: Client.Request, _: std.mem.Allocator, callbacks: Client.StreamCallbacks) void {
        const self: *BorrowedClient = @ptrCast(@alignCast(impl));
        self.record(request);
        if (callbacks.on_headers) |on_headers| on_headers(callbacks.ctx, self.status, &.{});
        var rest = self.body;
        while (rest.len > 0) {
            const chunk = self.buffer[0..@min(self.read_size, rest.len)];
            @memcpy(chunk, rest[0..chunk.len]);
            callbacks.on_chunk(callbacks.ctx, chunk);
            @memset(chunk, 0);
            rest = rest[chunk.len..];
        }
        callbacks.on_complete(callbacks.ctx);
    }

    fn record(self: *BorrowedClient, request: Client.Request) void {
        self.calls += 1;
        const allocator = self.log orelse return;
        self.sent_body = allocator.dupe(u8, request.body orelse "") catch @panic("OOM");
        const headers = allocator.dupe(Client.Header, request.headers) catch @panic("OOM");
        for (headers) |*header| header.* = .{
            .name = allocator.dupe(u8, header.name) catch @panic("OOM"),
            .value = allocator.dupe(u8, header.value) catch @panic("OOM"),
        };
        self.sent_headers = headers;
    }

    fn authHeaders(_: *const openai.OpenAIConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
        var headers = std.StringHashMap([]const u8).init(allocator);
        try headers.put("Authorization", "Bearer configured");
        return headers;
    }

    /// The header was sent exactly once, whichever case its name used
    fn expectHeader(self: *const BorrowedClient, name: []const u8, value: []const u8) !void {
        var found: usize = 0;
        for (self.sent_headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
            found += 1;
            try testing.expectEqualStrings(value, header.value);
        }
        try testing.expectEqual(1, found);
    }
};

fn capture(comptime T: type) *const fn (?*anyopaque, T) void {
    return struct {
        fn save(ctx: ?*anyopaque, result: T) void {
            const dest: *?T = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(dest.* == null);
            dest.* = result;
        }
    }.save;
}

test "chat owns the response body and accepts unknown fields" {
    var client: BorrowedClient = .{ .body =
        \\{"id":"r1","object":"chat.completion","created":1,"model":"served","service_tier":"default",
        \\"choices":[{"index":0,"finish_reason":"stop","logprobs":null,
        \\"message":{"role":"assistant","content":"Hello","refusal":null,"annotations":[]}}],
        \\"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5,"future_field":{"n":1}}}
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var provider = openai.createOpenAIWithSettings(testing.allocator, .{ .http_client = client.config().http_client });
    var model = provider.languageModel("gpt-4o");
    var result: ?sdk.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{sdk.language_model.systemMessage("hi")} }, arena.allocator(), capture(sdk.LanguageModelV3.GenerateResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqual(1, client.calls);
    try testing.expectEqualStrings("Hello", reply.content[0].text.text);
    try testing.expectEqual(.stop, reply.finish_reason);
    try testing.expectEqual(3, reply.usage.input_tokens.total.?);
}

test "chat releases partially built text, calls, citations, metadata and warnings" {
    try testing.checkAllAllocationFailures(testing.allocator, chatWithSources, .{});
}

fn chatWithSources(allocator: std.mem.Allocator) !void {
    const Result = openai.chat.language_model.GenerateResult;
    var client: BorrowedClient = .{ .body =
        \\{"id":"r1","object":"chat.completion","created":1,"model":"served",
        \\"choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":"Hello",
        \\"tool_calls":[{"id":"c1","type":"function","function":{"name":"lookup","arguments":"{}"}}],
        \\"annotations":[{"url_citation":{"url":"https://fixture.invalid","title":"Source"}}]}}]}
    };
    var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "gpt-4o", client.config());
    var result: ?Result = null;
    model.doGenerate(.{ .prompt = &.{}, .top_k = 3 }, allocator, capture(Result), &result);
    const reply = switch (result.?) {
        .ok => |r| r,
        .err => |err| return err,
    };
    defer {
        for (reply.content) |*part| part.deinit(allocator);
        allocator.free(reply.content);
        sdk.SharedV3Warning.freeClonedSlice(allocator, reply.warnings);
        if (reply.response_id) |id| allocator.free(id);
        if (reply.model_id) |id| allocator.free(id);
    }
    try testing.expectEqual(3, reply.content.len);
    try testing.expectEqualStrings("Hello", reply.content[0].text.text);
    try testing.expectEqualStrings("lookup", reply.content[1].tool_call.tool_name);
    try testing.expectEqualStrings("Source", reply.content[2].source.data.url.title.?);
    try testing.expectEqualStrings("r1", reply.response_id.?);
    try testing.expectEqualStrings("served", reply.model_id.?);
    try testing.expectEqualStrings("topK", reply.warnings[0].unsupported.feature);
}

test "chat reads the error body before the transport releases it" {
    var client: BorrowedClient = .{ .status = 429, .body = "{\"error\":{\"message\":\"slow down\"}}" };
    var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "gpt-4o", client.config());
    var diag: sdk.ErrorDiagnostic = .{};
    var result: ?sdk.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{}, .error_diagnostic = &diag }, testing.allocator, capture(sdk.LanguageModelV3.GenerateResult), &result);
    try testing.expectEqual(error.ApiCallError, result.?.failure);
    try testing.expectEqual(.rate_limit, diag.kind);
    try testing.expectEqualStrings("slow down", diag.message().?);
}

test "embedding owns the response body and accepts unknown fields" {
    const Embed = sdk.embedding_model.EmbeddingModelV3;
    var client: BorrowedClient = .{ .body =
        \\{"object":"list","model":"m","future_field":1,"data":[{"object":"embedding","index":0,"embedding":[0.5,1]}],
        \\"usage":{"prompt_tokens":4,"total_tokens":4}}
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = openai.OpenAIEmbeddingModel.init(testing.allocator, "text-embedding-3-small", client.config());
    var result: ?Embed.EmbedResult = null;
    model.asEmbeddingModel().doEmbed(.{ .values = &.{"hi"} }, arena.allocator(), capture(Embed.EmbedResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqualSlices(f32, &.{ 0.5, 1 }, reply.embeddings[0]);
    try testing.expectEqual(4, reply.usage.?.tokens);
}

test "embedding orders shuffled entries and releases partial results on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, embedShuffled, .{});
}

fn embedShuffled(allocator: std.mem.Allocator) !void {
    const Embed = sdk.embedding_model.EmbeddingModelV3;
    var client: BorrowedClient = .{ .body =
        \\{"object":"list","model":"m","data":[{"object":"embedding","index":1,"embedding":[2,3]},{"object":"embedding","index":0,"embedding":[0,1]}],"usage":{"prompt_tokens":4,"total_tokens":4}}
    };
    var model = openai.OpenAIEmbeddingModel.init(testing.allocator, "text-embedding-3-small", client.config());
    var result: ?Embed.EmbedResult = null;
    model.asEmbeddingModel().doEmbed(.{ .values = &.{ "first", "second" } }, allocator, capture(Embed.EmbedResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    defer {
        for (reply.embeddings) |vector| allocator.free(vector);
        allocator.free(reply.embeddings);
    }
    try testing.expectEqualSlices(f32, &.{ 0, 1 }, reply.embeddings[0]);
    try testing.expectEqualSlices(f32, &.{ 2, 3 }, reply.embeddings[1]);
}

test "embedding requires one nonempty vector of the same dimension per input" {
    const Embed = sdk.embedding_model.EmbeddingModelV3;
    const first =
        \\{"object":"embedding","index":0,"embedding":[0,1]}
    ;
    const empty =
        \\{"object":"embedding","index":1,"embedding":[]}
    ;
    const short =
        \\{"object":"embedding","index":1,"embedding":[2]}
    ;
    const out_of_range =
        \\{"object":"embedding","index":2,"embedding":[2,3]}
    ;
    const prefix =
        \\{"object":"list","model":"m","data":[
    ;
    const cases = [_][]const u8{
        prefix ++ first ++ "]}",
        prefix ++ first ++ "," ++ first ++ "]}",
        prefix ++ first ++ "," ++ empty ++ "]}",
        prefix ++ first ++ "," ++ short ++ "]}",
        prefix ++ first ++ "," ++ out_of_range ++ "]}",
    };
    for (cases) |body| {
        var client: BorrowedClient = .{ .body = body };
        var model = openai.OpenAIEmbeddingModel.init(testing.allocator, "text-embedding-3-small", client.config());
        var result: ?Embed.EmbedResult = null;
        model.asEmbeddingModel().doEmbed(.{ .values = &.{ "first", "second" } }, testing.allocator, capture(Embed.EmbedResult), &result);
        try testing.expect(result.? == .failure);
        try testing.expectEqual(error.InvalidResponse, result.?.failure);
    }
}

test "image owns the response body and accepts unknown fields" {
    const Image = sdk.image_model.ImageModelV3;
    var client: BorrowedClient = .{ .body =
        \\{"created":1,"data":[{"b64_json":"aW1n"}],
        \\"usage":{"input_tokens":1,"output_tokens":2,"total_tokens":3,"input_tokens_details":{"text_tokens":1,"image_tokens":0}}}
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = openai.OpenAIImageModel.init(testing.allocator, "gpt-image-1", client.config());
    var result: ?Image.GenerateResult = null;
    model.asImageModel().doGenerate(.{ .prompt = "cat", .n = 1 }, arena.allocator(), capture(Image.GenerateResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqualStrings("aW1n", reply.images.base64[0]);
}

test "speech owns the audio bytes" {
    const Speech = sdk.speech_model.SpeechModelV3;
    var client: BorrowedClient = .{ .body = "ID3audio" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = openai.OpenAISpeechModel.init(testing.allocator, "tts-1", client.config());
    var result: ?Speech.GenerateResult = null;
    model.asSpeechModel().doGenerate(.{ .text = "hi" }, arena.allocator(), capture(Speech.GenerateResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqualStrings("ID3audio", reply.audio.binary);
}

test "transcription owns the response body and accepts unknown fields" {
    const Transcription = sdk.transcription_model.TranscriptionModelV3;
    var client: BorrowedClient = .{ .body =
        \\{"task":"transcribe","language":"english","duration":1.5,"text":"Hello","usage":{"type":"duration","seconds":2}}
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = openai.OpenAITranscriptionModel.init(testing.allocator, "whisper-1", client.config());
    var result: ?Transcription.GenerateResult = null;
    model.asTranscriptionModel().doGenerate(.{ .audio = .{ .binary = "audio" }, .media_type = "audio/mpeg" }, arena.allocator(), capture(Transcription.GenerateResult), &result);
    const reply = switch (result.?) {
        .success => |r| r,
        .failure => |err| return err,
    };
    try testing.expectEqualStrings("Hello", reply.text);
    try testing.expectEqualStrings("en", reply.language.?);
}

test "chat captures the transport diagnostic before the callback returns" {
    var client: BorrowedClient = .{ .transport_error = true, .body = "request timed out" };
    var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "gpt-4o", client.config());
    var diag: sdk.ErrorDiagnostic = .{};
    var result: ?sdk.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{}, .error_diagnostic = &diag }, testing.allocator, capture(sdk.LanguageModelV3.GenerateResult), &result);
    try testing.expectEqual(error.ApiCallError, result.?.failure);
    try testing.expectEqual(.timeout, diag.kind);
    try testing.expect(diag.is_retryable);
    try testing.expectEqualStrings("request timed out", diag.message().?);
}

test "chat rejects malformed JSON even when new fields are allowed" {
    var client: BorrowedClient = .{ .body = "{\"future\":1," };
    var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "gpt-4o", client.config());
    var result: ?sdk.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{} }, testing.allocator, capture(sdk.LanguageModelV3.GenerateResult), &result);
    try testing.expectEqual(error.InvalidResponse, result.?.failure);
}

const StreamLog = struct {
    const Part = sdk.language_model.LanguageModelV3StreamPart;

    allocator: std.mem.Allocator,
    parts: std.ArrayList(Part) = .empty,
    failure: ?anyerror = null,
    completed: usize = 0,

    fn callbacks(self: *StreamLog) sdk.LanguageModelV3.StreamCallbacks {
        return .{ .on_part = onPart, .on_error = onError, .on_complete = onComplete, .ctx = self };
    }

    fn onPart(ctx: ?*anyopaque, part: Part) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.parts.append(self.allocator, part) catch @panic("OOM");
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.failure = err;
    }

    fn onComplete(ctx: ?*anyopaque, _: ?sdk.LanguageModelV3.StreamCompleteInfo) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.completed += 1;
    }

    fn expectParts(self: *const StreamLog, expected: []const std.meta.Tag(Part)) !void {
        const tags = try testing.allocator.alloc(std.meta.Tag(Part), self.parts.items.len);
        defer testing.allocator.free(tags);
        for (tags, self.parts.items) |*tag, part| tag.* = part;
        try testing.expectEqualSlices(std.meta.Tag(Part), expected, tags);
    }
};

fn sse(comptime events: []const []const u8) []const u8 {
    return comptime blk: {
        var body: []const u8 = "";
        for (events) |event| body = body ++ "data: " ++ event ++ "\r\n\r\n";
        break :blk body;
    };
}

test "chat streams text and tool calls split across transport reads" {
    const body = comptime sse(&.{
        \\{"id":"c1","object":"chat.completion.chunk","created":1,"model":"served","service_tier":"default","choices":[{"index":0,"delta":{"role":"assistant","content":"","refusal":null},"logprobs":null,"finish_reason":null}],"usage":null}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[{"index":0,"delta":{"content":"Café "},"finish_reason":null}]}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[{"index":0,"delta":{"content":"☕"},"finish_reason":null}]}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"weather","arguments":""}}]},"finish_reason":null}]}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\":"}}]},"finish_reason":null}]}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Paris\"}"}}]},"finish_reason":null}]}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
        ,
        \\{"id":"c1","created":1,"model":"served","choices":[],"usage":{"prompt_tokens":9,"completion_tokens":4,"total_tokens":13}}
        ,
        "[DONE]",
    });
    for ([_]usize{ 1, 7, 2048 }) |read_size| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var client: BorrowedClient = .{ .body = body, .read_size = read_size, .log = a };
        var log: StreamLog = .{ .allocator = a };
        {
            var provider = openai.createOpenAIWithSettings(testing.allocator, .{ .api_key = "test-key", .http_client = client.config().http_client });
            defer provider.deinit();
            var model = provider.languageModel("gpt-4o");
            model.asLanguageModel().doStream(.{ .prompt = &.{sdk.language_model.systemMessage("hi")} }, a, log.callbacks());
        }

        try testing.expectEqual(null, log.failure);
        try testing.expectEqual(1, log.completed);
        try testing.expectEqual(1, client.calls);
        try client.expectHeader("Authorization", "Bearer test-key");
        const request = try std.json.parseFromSliceLeaky(std.json.Value, a, client.sent_body, .{});
        try testing.expect(request.object.get("stream").?.bool);
        try testing.expect(request.object.get("stream_options").?.object.get("include_usage").?.bool);

        // The parts stay valid after the transport and the provider are done
        try log.expectParts(&.{
            .stream_start,     .response_metadata, .text_start, .text_delta,     .text_delta, .tool_input_start,
            .tool_input_delta, .tool_input_delta,  .text_end,   .tool_input_end, .tool_call,  .finish,
        });
        const parts = log.parts.items;
        try testing.expectEqualStrings("served", parts[1].response_metadata.model_id.?);
        try testing.expectEqualStrings("Café ", parts[3].text_delta.delta);
        try testing.expectEqualStrings("☕", parts[4].text_delta.delta);
        try testing.expectEqualStrings("call_1", parts[10].tool_call.tool_call_id);
        try testing.expectEqualStrings("weather", parts[10].tool_call.tool_name);
        try testing.expectEqualStrings("{\"city\":\"Paris\"}", parts[10].tool_call.input);
        try testing.expectEqual(.tool_calls, parts[11].finish.finish_reason);
        try testing.expectEqual(9, parts[11].finish.usage.input_tokens.total.?);
        try testing.expectEqual(4, parts[11].finish.usage.output_tokens.total.?);
    }
}

test "chat stream reports an error status without finishing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var client: BorrowedClient = .{ .status = 401, .body = "{\"error\":{\"message\":\"bad key\"}}" };
    var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "gpt-4o", client.config());
    var diag: sdk.ErrorDiagnostic = .{};
    var log: StreamLog = .{ .allocator = arena.allocator() };
    model.asLanguageModel().doStream(.{ .prompt = &.{}, .error_diagnostic = &diag }, arena.allocator(), log.callbacks());
    try testing.expectEqual(error.ApiCallError, log.failure.?);
    try testing.expectEqual(0, log.completed);
    try log.expectParts(&.{.stream_start});
    try testing.expectEqual(.authentication, diag.kind);
    try testing.expectEqualStrings("bad key", diag.message().?);
}

test "chat warnings outlive the request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The storage stays mapped, so a warning that still points into it reads zeros.
    const storage = try a.alloc(u8, 256 * 1024);
    var requests = std.heap.FixedBufferAllocator.init(storage);
    var client: BorrowedClient = .{ .body = "{\"id\":\"r1\",\"object\":\"chat.completion\",\"created\":1,\"model\":\"served\",\"choices\":[]}" };
    var model = openai.OpenAIChatLanguageModel.init(requests.allocator(), "gpt-4o", client.config());
    const options: sdk.language_model.LanguageModelV3CallOptions = .{
        .prompt = &.{},
        .tools = &.{.{ .provider = .{ .id = "openai.web_search", .name = "web_search", .args = .init(a) } }},
    };
    const expected = "Provider tool 'web_search' is not supported in chat API";

    var result: ?sdk.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(options, a, capture(sdk.LanguageModelV3.GenerateResult), &result);
    @memset(storage, 0);
    try testing.expectEqualStrings(expected, result.?.success.warnings[0].other.message);

    requests.reset();
    client.body = "data: [DONE]\n\n";
    var log: StreamLog = .{ .allocator = a };
    model.asLanguageModel().doStream(options, a, log.callbacks());
    @memset(storage, 0);
    try testing.expectEqual(null, log.failure);
    try testing.expectEqualStrings(expected, log.parts.items[0].stream_start.warnings[0].other.message);
}

test "per-call headers replace configured ones regardless of case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client: BorrowedClient = .{ .body = "{}", .log = a };
    var config = client.config();
    config.headers_fn = BorrowedClient.authHeaders;
    var headers = std.StringHashMap([]const u8).init(a);
    try headers.put("authorization", "Bearer per-call");

    const Chat = sdk.LanguageModelV3.GenerateResult;
    var chat = openai.OpenAIChatLanguageModel.init(a, "gpt-4o", config);
    var chat_result: ?Chat = null;
    chat.asLanguageModel().doGenerate(.{ .prompt = &.{}, .headers = headers }, a, capture(Chat), &chat_result);
    try client.expectHeader("Authorization", "Bearer per-call");

    const Embed = sdk.embedding_model.EmbeddingModelV3.EmbedResult;
    var embedding = openai.OpenAIEmbeddingModel.init(a, "text-embedding-3-small", config);
    var embed_result: ?Embed = null;
    embedding.asEmbeddingModel().doEmbed(.{ .values = &.{"hi"}, .headers = headers }, a, capture(Embed), &embed_result);
    try client.expectHeader("Authorization", "Bearer per-call");

    const Image = sdk.image_model.ImageModelV3.GenerateResult;
    var image = openai.OpenAIImageModel.init(a, "gpt-image-1", config);
    var image_result: ?Image = null;
    image.asImageModel().doGenerate(.{ .prompt = "cat", .n = 1, .headers = headers }, a, capture(Image), &image_result);
    try client.expectHeader("Authorization", "Bearer per-call");

    const Speech = sdk.speech_model.SpeechModelV3.GenerateResult;
    var speech = openai.OpenAISpeechModel.init(a, "tts-1", config);
    var speech_result: ?Speech = null;
    speech.asSpeechModel().doGenerate(.{ .text = "hi", .headers = headers }, a, capture(Speech), &speech_result);
    try client.expectHeader("Authorization", "Bearer per-call");

    const Transcription = sdk.transcription_model.TranscriptionModelV3.GenerateResult;
    var transcription = openai.OpenAITranscriptionModel.init(a, "whisper-1", config);
    var transcription_result: ?Transcription = null;
    transcription.asTranscriptionModel().doGenerate(.{ .audio = .{ .binary = "audio" }, .media_type = "audio/mpeg", .headers = headers }, a, capture(Transcription), &transcription_result);
    try client.expectHeader("Authorization", "Bearer per-call");
    try testing.expectEqual(5, client.calls);
}

test "transcription keeps the requested temperature through multipart serialization" {
    const Result = sdk.transcription_model.TranscriptionModelV3.GenerateResult;
    for ([_]f64{ 0.375, 1e-35 }) |temperature| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var client: BorrowedClient = .{ .body = "{\"text\":\"ok\"}", .log = a };
        var model = openai.OpenAITranscriptionModel.init(testing.allocator, "whisper-1", client.config());
        var options = sdk.JsonObject.init(a);
        try options.put("temperature", .{ .float = temperature });
        try options.put("timestamps", .{ .string = "segment" });
        var result: ?Result = null;
        model.asTranscriptionModel().doGenerate(.{
            .audio = .{ .binary = "audio" },
            .media_type = "audio/mpeg",
            .provider_options = options,
        }, a, capture(Result), &result);
        try testing.expect(result.? == .success);
        try testing.expect(std.mem.indexOf(u8, client.sent_body, "name=\"timestamp_granularities[]\"\r\n\r\nsegment\r\n") != null);
        const field = try std.fmt.allocPrint(a, "name=\"temperature\"\r\n\r\n{d}\r\n", .{temperature});
        try testing.expect(std.mem.indexOf(u8, client.sent_body, field) != null);
    }
}

test "transcription sends exactly the decoded audio bytes in the multipart file" {
    const Result = sdk.transcription_model.TranscriptionModelV3.GenerateResult;
    const header = "name=\"file\"; filename=\"audio.mp3\"\r\nContent-Type: audio/mpeg\r\n\r\n";
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @as(u8, @intCast(i)) *% 139;
    var encoded: [88]u8 = undefined;
    for (1..bytes.len + 1) |len| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var client: BorrowedClient = .{ .body = "{\"text\":\"ok\"}", .log = a };
        var model = openai.OpenAITranscriptionModel.init(testing.allocator, "whisper-1", client.config());
        var result: ?Result = null;
        model.asTranscriptionModel().doGenerate(.{
            .audio = .{ .base64 = std.base64.standard.Encoder.encode(&encoded, bytes[0..len]) },
            .media_type = "audio/mpeg",
        }, a, capture(Result), &result);
        try testing.expect(result.? == .success);
        try testing.expectEqual(1, client.calls);
        const offset = std.mem.indexOf(u8, client.sent_body, header) orelse return error.TestUnexpectedResult;
        const payload = client.sent_body[offset + header.len ..];
        try testing.expect(std.mem.startsWith(u8, payload, bytes[0..len]));
        try testing.expect(std.mem.startsWith(u8, payload[len..], "\r\n--"));
    }
}

test "transcription rejects malformed base64 before sending an HTTP request" {
    const Result = sdk.transcription_model.TranscriptionModelV3.GenerateResult;
    var client: BorrowedClient = .{ .body = "{\"text\":\"ok\"}" };
    var model = openai.OpenAITranscriptionModel.init(testing.allocator, "whisper-1", client.config());
    for ([_][]const u8{ "A", "!!!!", "A===" }) |invalid| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var result: ?Result = null;
        model.asTranscriptionModel().doGenerate(.{
            .audio = .{ .base64 = invalid },
            .media_type = "audio/mpeg",
        }, arena.allocator(), capture(Result), &result);
        try testing.expect(result.? == .failure);
        try testing.expectEqual(0, client.calls);
    }
}

test "image generation rejects over-limit and edit inputs before transport" {
    const Result = sdk.image_model.ImageModelV3.GenerateResult;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client = BorrowedClient{ .body = "{\"data\":[]}" };
    var model = openai.OpenAIImageModel.init(a, "dall-e-3", client.config());
    var reply: ?Result = null;
    const iface = model.asImageModel();
    iface.doGenerate(.{ .prompt = "cat", .n = 2 }, a, capture(Result), &reply);
    try testing.expectEqual(error.TooManyImages, reply.?.failure);
    const edit = sdk.image_model.ImageModelV3File{ .file = .{ .media_type = "image/png", .data = .{ .binary = "cutout" } } };
    reply = null;
    iface.doGenerate(.{ .prompt = "cat", .files = &.{edit} }, a, capture(Result), &reply);
    try testing.expectEqual(error.UnsupportedImageEdit, reply.?.failure);
    reply = null;
    iface.doGenerate(.{ .prompt = "cat", .mask = edit }, a, capture(Result), &reply);
    try testing.expectEqual(error.UnsupportedImageEdit, reply.?.failure);
    try testing.expectEqual(0, client.calls);
}

test "image generation applies the selected provider options" {
    const Result = sdk.image_model.ImageModelV3.GenerateResult;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client = BorrowedClient{ .body = "{\"data\":[]}", .log = a };
    var model = openai.OpenAIImageModel.init(a, "dall-e-3", client.config());
    var opts = sdk.SharedV3ProviderOptions.init(a);
    var values = sdk.JsonObject.init(a);
    try values.put("quality", .{ .string = "hd" });
    try values.put("style", .{ .string = "vivid" });
    try values.put("user", .{ .string = "test-user" });
    try opts.put("openai", values);
    var reply: ?Result = null;
    model.asImageModel().doGenerate(.{ .prompt = "cat", .provider_options = opts }, a, capture(Result), &reply);
    try testing.expect(reply.? == .success);
    const body = try std.json.parseFromSlice(std.json.Value, a, client.sent_body, .{});
    try testing.expectEqualStrings("hd", body.value.object.get("quality").?.string);
    try testing.expectEqualStrings("vivid", body.value.object.get("style").?.string);
    try testing.expectEqualStrings("test-user", body.value.object.get("user").?.string);
}

test "image generation rolls back every partially allocated result" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const Result = sdk.image_model.ImageModelV3.GenerateResult;
            var client: BorrowedClient = .{ .body =
                \\{"data":[{"b64_json":"YQ=="},{"b64_json":"Yg=="}]}
            };
            var model = openai.OpenAIImageModel.init(testing.allocator, "gpt-image-1", client.config());
            var result: ?Result = null;
            model.asImageModel().doGenerate(.{ .prompt = "landscape", .n = 2, .seed = 42 }, allocator, capture(Result), &result);
            const reply = switch (result.?) {
                .success => |value| value,
                .failure => |failure| return failure,
            };
            defer {
                allocator.free(reply.response.model_id);
                allocator.free(reply.warnings);
                for (reply.images.base64) |encoded| allocator.free(encoded);
                allocator.free(reply.images.base64);
            }
            try testing.expectEqual(1, reply.warnings.len);
            try testing.expectEqualStrings("Yg==", reply.images.base64[1]);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "chat rejects a tool call without a usable call id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "\"id\":\"\"," }) |id| {
        const body = try std.mem.concat(arena.allocator(), u8, &.{
            \\{"id":"r1","object":"chat.completion","created":1,"model":"served","choices":[{"index":0,
            \\"message":{"role":"assistant","tool_calls":[{
            ,
            id,
            \\"type":"function","function":{"name":"weather","arguments":"{}"}}]}}]}
        });
        var client: BorrowedClient = .{ .body = body };
        var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "fixture", client.config());
        var result: ?sdk.LanguageModelV3.GenerateResult = null;
        model.asLanguageModel().doGenerate(.{ .prompt = &.{} }, arena.allocator(), capture(sdk.LanguageModelV3.GenerateResult), &result);
        switch (result.?) {
            .success => return error.ExpectedInvalidResponse,
            .failure => |err| try testing.expectEqual(error.InvalidResponse, err),
        }
        try testing.expectEqual(1, client.calls);
    }
}
