//! Helpers for provider tests. They run a provider against `MockHttpClient`.
const std = @import("std");
const provider_v3 = @import("provider").provider;
const lm = @import("provider").language_model;
const MockHttpClient = @import("http/mock-client.zig").MockHttpClient;

fn languageModel(provider: provider_v3.ProviderV3, model_id: []const u8) !lm.LanguageModelV3 {
    return switch (provider.languageModel(model_id)) {
        .success => |model| model,
        .failure => |err| err,
        else => error.NoSuchModel,
    };
}

/// Send one user message through the provider interface, as the `ai` package does
pub fn generate(provider: provider_v3.ProviderV3, model_id: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Outcome = struct {
        fn receive(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
            const outcome: *?anyerror = @ptrCast(@alignCast(ctx.?));
            outcome.* = switch (result) {
                .success => null,
                .failure => |err| err,
            };
        }
    };
    var outcome: ?anyerror = error.NoCallback;
    const model = try languageModel(provider, model_id);
    const prompt = [_]lm.LanguageModelV3Message{try lm.userTextMessage(arena.allocator(), "Hello")};
    model.doGenerate(.{ .prompt = &prompt }, arena.allocator(), Outcome.receive, &outcome);
    if (outcome) |err| return err;
}

/// Check that requests carry the `api_key` and `headers` from the provider settings
pub fn expectConfiguredHeaders(comptime create: anytype, response_body: []const u8, key_header: []const u8, key_value: []const u8) !void {
    var client = MockHttpClient.init(std.testing.allocator);
    defer client.deinit();
    client.setResponse(.{ .body = response_body });
    var headers = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer headers.deinit();
    try headers.put("X-Team", "docs");

    var provider = create(std.testing.allocator, .{ .api_key = "configured-key", .headers = headers, .http_client = client.asInterface() });
    defer provider.deinit();
    try generate(provider.asProvider(), "model-1");

    const request = client.lastRequest() orelse return error.NoRequest;
    try std.testing.expectEqualStrings(key_value, request.header(key_header) orelse return error.NoApiKey);
    try std.testing.expectEqualStrings("docs", request.header("X-Team") orelse return error.NoCustomHeader);
}

const StreamLog = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    tool_call: ?lm.LanguageModelV3ToolCall = null,
    finish_reason: ?lm.LanguageModelV3FinishReason = null,
    usage: lm.LanguageModelV3Usage = lm.LanguageModelV3Usage.init(),
    failure: ?anyerror = null,
    completed: usize = 0,

    fn from(ctx: ?*anyopaque) *StreamLog {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const log = from(ctx);
        switch (part) {
            .text_delta => |delta| log.text.appendSlice(log.allocator, delta.delta) catch |err| {
                log.failure = err;
            },
            .tool_call => |call| log.tool_call = call,
            .finish => |finish| {
                log.finish_reason = finish.finish_reason;
                log.usage = finish.usage;
            },
            .@"error" => log.failure = error.ErrorPart,
            else => {},
        }
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        from(ctx).failure = err;
    }

    fn onComplete(ctx: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
        from(ctx).completed += 1;
    }
};

/// Check that `chunks`, which stream "Hello", a `weather` call for Oslo and three
/// input tokens, arrive intact, and that the request carries the headers of the call
pub fn expectWeatherStream(comptime create: anytype, chunks: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var client = MockHttpClient.init(std.testing.allocator);
    defer client.deinit();
    client.setStreamingChunks(chunks);
    var provider = create(std.testing.allocator, .{ .api_key = "configured-key", .http_client = client.asInterface() });
    defer provider.deinit();
    const model = try languageModel(provider.asProvider(), "model-1");

    var headers = std.StringHashMap([]const u8).init(arena.allocator());
    try headers.put("X-Request", "42");
    var log = StreamLog{ .allocator = arena.allocator() };
    const prompt = [_]lm.LanguageModelV3Message{try lm.userTextMessage(arena.allocator(), "Hello")};
    model.doStream(.{ .prompt = &prompt, .headers = headers }, arena.allocator(), .{
        .on_part = StreamLog.onPart,
        .on_error = StreamLog.onError,
        .on_complete = StreamLog.onComplete,
        .ctx = &log,
    });

    if (log.failure) |err| return err;
    try std.testing.expectEqualStrings("Hello", log.text.items);
    const call = log.tool_call orelse return error.NoToolCall;
    try std.testing.expectEqualStrings("weather", call.tool_name);
    try std.testing.expectEqualStrings("{\"city\":\"Oslo\"}", call.input);
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.tool_calls, log.finish_reason.?);
    try std.testing.expectEqual(3, log.usage.input_tokens.total.?);
    try std.testing.expectEqual(1, log.completed);
    try std.testing.expectEqualStrings("42", client.lastRequest().?.header("X-Request") orelse return error.NoCallHeader);
}
