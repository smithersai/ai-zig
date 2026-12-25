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

    const vtable: Client.VTable = .{ .request = send, .requestStreaming = noStream, .cancel = null };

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

    fn send(impl: *anyopaque, _: Client.Request, _: std.mem.Allocator, receive: *const fn (?*anyopaque, Client.Response) void, fail: *const fn (?*anyopaque, Client.HttpError) void, ctx: ?*anyopaque) void {
        const self: *BorrowedClient = @ptrCast(@alignCast(impl));
        self.calls += 1;
        const body = self.buffer[0..self.body.len];
        @memcpy(body, self.body);
        if (self.transport_error) {
            fail(ctx, .{ .kind = .timeout, .message = body });
        } else {
            receive(ctx, .{ .status_code = self.status, .headers = &.{}, .body = body });
        }
        @memset(body, 0);
    }

    fn noStream(_: *anyopaque, _: Client.Request, _: std.mem.Allocator, _: Client.StreamCallbacks) void {
        unreachable;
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
    try testing.expectEqual(.network, diag.kind);
    try testing.expectEqualStrings("request timed out", diag.message().?);
}

test "chat rejects malformed JSON even when new fields are allowed" {
    var client: BorrowedClient = .{ .body = "{\"future\":1," };
    var model = openai.OpenAIChatLanguageModel.init(testing.allocator, "gpt-4o", client.config());
    var result: ?sdk.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{} }, testing.allocator, capture(sdk.LanguageModelV3.GenerateResult), &result);
    try testing.expectEqual(error.InvalidResponse, result.?.failure);
}
