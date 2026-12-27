//! Stream two pieces of text through the OpenAI adapter with an in-memory transport.
const std = @import("std");
const ai = @import("ai");
const openai = @import("openai");
const utils = @import("provider-utils");

const Output = struct {
    deltas: usize = 0,
    completions: usize = 0,
    failure: ?anyerror = null,

    fn from(ctx: ?*anyopaque) *Output {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn onPart(part: ai.StreamPart, ctx: ?*anyopaque) void {
        if (part == .text_delta) {
            from(ctx).deltas += 1;
            if (!@import("builtin").is_test) std.debug.print("{s}", .{part.text_delta.text});
        }
    }

    fn onError(err: anyerror, ctx: ?*anyopaque) void {
        from(ctx).failure = err;
    }

    fn onComplete(ctx: ?*anyopaque) void {
        from(ctx).completions += 1;
        if (!@import("builtin").is_test) std.debug.print("\n", .{});
    }
};

pub fn main(init: std.process.Init) !void {
    try run(init.gpa);
}

test "split events reach stream callbacks and the accumulated result" {
    try run(std.testing.allocator);
}

fn run(allocator: std.mem.Allocator) !void {
    var mock = utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    // An HTTP chunk can end in the middle of a server-sent event.
    mock.setStreamingChunks(&.{
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel",
        "lo, \"}}]}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Zig!\"},\"finish_reason\":\"stop\"}]}\n\n",
        "data: [DONE]\n\n",
    });
    var provider = openai.createOpenAIWithSettings(allocator, .{
        .api_key = "mock",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var chat = provider.languageModel("gpt-4o");
    var model = chat.asLanguageModel();
    var output = Output{};
    const result = try ai.streamText(allocator, .{
        .model = &model,
        .prompt = "Greet Zig",
        .callbacks = .{
            .on_part = Output.onPart,
            .on_error = Output.onError,
            .on_complete = Output.onComplete,
            .context = &output,
        },
    });
    defer {
        result.deinit();
        allocator.destroy(result);
    }
    if (output.failure) |err| return err;
    if (mock.requestCount() != 1 or output.deltas != 2 or output.completions != 1 or
        !result.is_complete or !std.mem.eql(u8, result.getText(), "Hello, Zig!"))
        return error.UnexpectedStream;
}
