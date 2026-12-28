//! Tests of the SDK functions against a model that plays back scripted replies.
const std = @import("std");
const provider_types = @import("provider");
const ai = @import("index.zig");

const testing = std.testing;
const CallOptions = provider_types.LanguageModelV3CallOptions;
const Content = provider_types.LanguageModelV3Content;
const LanguageModelV3 = provider_types.LanguageModelV3;
const LanguageModelV3Usage = provider_types.LanguageModelV3Usage;
const StreamMetadata = @FieldType(provider_types.LanguageModelV3StreamPart, "response_metadata");

const ScriptedModel = struct {
    const Self = @This();

    replies: []const []const Content,
    cancel_on_reply: ?*ai.RequestContext = null,
    emit_error: bool = false,
    fail_stream: bool = false,
    initial_failures: []const u16 = &.{},
    stream_metadata: []const StreamMetadata = &.{},
    /// Inspects what the model was sent, given the index of the call
    check: *const fn (call: usize, options: CallOptions) anyerror!void = noCheck,
    check_error: ?anyerror = null,
    calls: usize = 0,

    fn noCheck(_: usize, _: CallOptions) anyerror!void {}

    fn next(self: *Self, options: CallOptions) ?[]const Content {
        self.check(self.calls, options) catch |err| {
            if (self.check_error == null) self.check_error = err;
        };
        if (self.cancel_on_reply) |request| request.cancel();
        defer self.calls += 1;
        return if (self.calls < self.replies.len) self.replies[self.calls] else null;
    }

    fn expectCalls(self: *const Self, count: usize) !void {
        if (self.check_error) |err| return err;
        try testing.expectEqual(count, self.calls);
    }

    pub fn getProvider(_: *const Self) []const u8 {
        return "scripted";
    }

    pub fn getModelId(_: *const Self) []const u8 {
        return "scripted-model";
    }

    pub fn getSupportedUrls(
        _: *const Self,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
    }

    fn finishReason(reply: []const Content) provider_types.LanguageModelV3FinishReason {
        for (reply) |item| if (item == .tool_call) return .tool_calls;
        return .stop;
    }

    pub fn doGenerate(
        self: *Self,
        options: CallOptions,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        if (self.calls < self.initial_failures.len) {
            const code = self.initial_failures[self.calls];
            _ = self.next(options);
            if (options.error_diagnostic) |diag| diag.populateFromResponse(code, "failed");
            return callback(ctx, .{ .failure = error.ApiCallError });
        }
        const reply = self.next(options) orelse return callback(ctx, .{ .failure = error.OutOfReplies });
        // Real providers allocate what they return
        const content = allocator.alloc(Content, reply.len) catch |err| return callback(ctx, .{ .failure = err });
        for (reply, content) |item, *copy| {
            copy.* = item.clone(allocator) catch |err| return callback(ctx, .{ .failure = err });
        }
        callback(ctx, .{ .success = .{
            .content = content,
            .finish_reason = finishReason(reply),
            .usage = LanguageModelV3Usage.initWithTotals(3, 5),
        } });
    }

    pub fn doStream(self: *Self, options: CallOptions, allocator: std.mem.Allocator, callbacks: LanguageModelV3.StreamCallbacks) void {
        const call_index = self.calls;
        const reply = self.next(options) orelse return callbacks.on_error(callbacks.ctx, error.OutOfReplies);
        if (call_index < self.stream_metadata.len) {
            callbacks.on_part(callbacks.ctx, .{ .response_metadata = self.stream_metadata[call_index] });
        }
        for (reply) |item| switch (item) {
            .text => |text| for (0..text.text.len) |i| {
                const delta = allocator.dupe(u8, text.text[i .. i + 1]) catch @panic("OOM in test");
                callbacks.on_part(callbacks.ctx, provider_types.language_model.textDelta("0", delta));
            },
            .reasoning => |reasoning| callbacks.on_part(callbacks.ctx, .{ .reasoning_delta = .{
                .id = "reasoning",
                .delta = reasoning.text,
            } }),
            .tool_call => |call| {
                callbacks.on_part(callbacks.ctx, .{ .tool_input_start = .{
                    .id = call.tool_call_id,
                    .tool_name = call.tool_name,
                    .provider_executed = call.provider_executed,
                } });
                callbacks.on_part(callbacks.ctx, .{ .tool_input_delta = .{ .id = call.tool_call_id, .delta = call.input } });
                callbacks.on_part(callbacks.ctx, .{ .tool_input_end = .{ .id = call.tool_call_id } });
                callbacks.on_part(callbacks.ctx, .{ .tool_call = call });
            },
            .tool_result => |result| callbacks.on_part(callbacks.ctx, .{ .tool_result = result }),
            else => {},
        };
        if (self.emit_error) callbacks.on_part(callbacks.ctx, .{
            .@"error" = .{ .err = error.Interrupted, .message = "interrupted" },
        });
        if (self.fail_stream) callbacks.on_error(callbacks.ctx, error.Interrupted);
        if (self.emit_error or self.fail_stream)
            callbacks.on_part(callbacks.ctx, provider_types.language_model.textDelta("0", "late"));
        callbacks.on_part(callbacks.ctx, .{ .finish = .{
            .usage = LanguageModelV3Usage.initWithTotals(3, 5),
            .finish_reason = finishReason(reply),
        } });
        callbacks.on_complete(callbacks.ctx, null);
    }
};

fn textReply(comptime text: []const u8) []const Content {
    return comptime &.{provider_types.language_model.textContent(text)};
}

/// Text a tool returns is only valid until its next call, so results must be copied
var weather_buf: [64]u8 = undefined;

fn weather(input: std.json.Value, context: ?*anyopaque) anyerror!std.json.Value {
    const runs: *usize = @ptrCast(@alignCast(context.?));
    runs.* += 1;
    const city = input.object.get("city").?.string;
    return .{ .string = try std.fmt.bufPrint(&weather_buf, "sunny in {s}", .{city}) };
}

const weather_tool = ai.ToolDefinition{
    .name = "weather",
    .description = "Look up the weather",
    .parameters = .{ .object = .empty },
    .execute = weather,
};

const weather_replies = [_][]const Content{
    &.{
        provider_types.language_model.textContent("Checking. "),
        provider_types.language_model.toolCallContent("call-1", "weather", "{\"city\":\"Oslo\"}"),
        provider_types.language_model.toolCallContent("call-2", "weather", "{\"city\":\"Rome\"}"),
    },
    &.{
        provider_types.language_model.textContent("Oslo and Rome "),
        provider_types.language_model.textContent("are sunny."),
    },
};

fn checkWeatherCall(call: usize, options: CallOptions) anyerror!void {
    try testing.expectEqual(1, options.tools.?.len);
    try testing.expectEqualStrings("weather", options.tools.?[0].function.name);
    try testing.expect(options.tool_choice.? == .auto);
    if (call == 0) return testing.expectEqual(1, options.prompt.len);

    try testing.expectEqual(3, options.prompt.len);
    const said = options.prompt[1].content.assistant;
    try testing.expectEqual(3, said.len);
    try testing.expectEqualStrings("Oslo", said[1].tool_call.input.get("city").?.asString().?);
    const results = options.prompt[2].content.tool;
    try testing.expectEqual(2, results.len);
    try testing.expectEqualStrings("call-1", results[0].tool_call_id);
    try testing.expectEqualStrings("sunny in Oslo", results[0].output.text.value);
    try testing.expectEqualStrings("sunny in Rome", results[1].output.text.value);
}

test "generateText runs tools and answers from their results" {
    var scripted = ScriptedModel{ .replies = &weather_replies, .check = checkWeatherCall };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var runs: usize = 0;
    var result = try ai.generateText(testing.allocator, .{
        .model = &model,
        .prompt = "Weather?",
        .tools = &.{weather_tool},
        .max_steps = 5,
        .context = &runs,
    });
    defer result.deinit(testing.allocator);

    try scripted.expectCalls(2);
    try testing.expectEqual(2, runs);
    try testing.expectEqualStrings("Oslo and Rome are sunny.", result.text);
    try testing.expectEqual(2, result.steps.len);
    try testing.expectEqualStrings("Checking. ", result.steps[0].text);
    try testing.expectEqualStrings("sunny in Oslo", result.steps[0].tool_results[0].output.string);
    try testing.expectEqual(6, result.total_usage.input_tokens.?);
    try testing.expectEqual(8, result.steps[0].usage.total_tokens.?);
    try testing.expectEqual(8, result.usage.total_tokens.?);
    try testing.expectEqual(16, result.total_usage.total_tokens.?);
    try testing.expectEqual(16, result.totalTokens());
}

const provider_weather_tool = ai.ToolDefinition{
    .name = "forecast",
    .parameters = .{ .object = .empty },
    .execute = struct {
        fn execute(_: std.json.Value, _: ?*anyopaque) anyerror!std.json.Value {
            return error.UnexpectedProviderToolExecution;
        }
    }.execute,
};

const provider_weather_call: Content = .{ .tool_call = .{
    .tool_call_id = "provider-call",
    .tool_name = "forecast",
    .input = "{\"city\":\"Rome\"}",
    .provider_executed = true,
} };

const provider_weather_result: Content = .{ .tool_result = .{
    .tool_call_id = "provider-call",
    .tool_name = "forecast",
    .result = .{ .string = "rain in Rome" },
} };

const mixed_weather_replies = [_][]const Content{
    &.{
        provider_types.language_model.reasoningContent("Check both. "),
        provider_weather_call,
        provider_types.language_model.toolCallContent("local-call", "weather", "{\"city\":\"Oslo\"}"),
        provider_weather_result,
    },
    &.{
        provider_types.language_model.reasoningContent("Summarize."),
        provider_types.language_model.textContent("Oslo is sunny and Rome is rainy."),
    },
};

fn checkMixedWeatherCall(call: usize, options: CallOptions) anyerror!void {
    if (call == 0) return testing.expectEqual(1, options.prompt.len);

    try testing.expectEqual(3, options.prompt.len);
    const assistant = options.prompt[1].content.assistant;
    try testing.expectEqual(4, assistant.len);
    try testing.expectEqualStrings("Check both. ", assistant[0].reasoning.text);
    try testing.expectEqualStrings("provider-call", assistant[1].tool_call.tool_call_id);
    try testing.expect(assistant[1].tool_call.provider_executed);
    try testing.expectEqualStrings("local-call", assistant[2].tool_call.tool_call_id);
    try testing.expect(!assistant[2].tool_call.provider_executed);
    try testing.expectEqualStrings("provider-call", assistant[3].tool_result.tool_call_id);
    try testing.expectEqualStrings("rain in Rome", assistant[3].tool_result.output.text.value);

    const local = options.prompt[2].content.tool;
    try testing.expectEqual(1, local.len);
    try testing.expectEqualStrings("local-call", local[0].tool_call_id);
    try testing.expectEqualStrings("sunny in Oslo", local[0].output.text.value);
}

fn expectMixedWeatherResults(results: []const ai.ToolResult) !void {
    try testing.expectEqual(2, results.len);
    try testing.expectEqualStrings("provider-call", results[0].tool_call_id);
    try testing.expectEqualStrings("rain in Rome", results[0].output.string);
    try testing.expectEqualStrings("local-call", results[1].tool_call_id);
    try testing.expectEqualStrings("sunny in Oslo", results[1].output.string);
}

test "generateText carries provider tool results alongside local tool output" {
    var scripted = ScriptedModel{ .replies = &mixed_weather_replies, .check = checkMixedWeatherCall };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var runs: usize = 0;
    var result = try ai.generateText(testing.allocator, .{
        .model = &model,
        .prompt = "Weather in Oslo and Rome?",
        .tools = &.{ weather_tool, provider_weather_tool },
        .max_steps = 2,
        .context = &runs,
    });
    defer result.deinit(testing.allocator);

    try scripted.expectCalls(2);
    try testing.expectEqual(1, runs);
    try testing.expectEqual(2, result.steps.len);
    try expectMixedWeatherResults(result.steps[0].tool_results);
    try testing.expectEqualStrings("Oslo is sunny and Rome is rainy.", result.text);
}

test "generateText returns calls it cannot run" {
    var scripted = ScriptedModel{ .replies = &.{
        &.{provider_types.language_model.toolCallContent("call-1", "search", "{\"q\":")},
    } };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var result = try ai.generateText(testing.allocator, .{
        .model = &model,
        .prompt = "Search",
        .tools = &.{.{ .name = "search", .parameters = .{ .object = .empty } }},
        .max_steps = 5,
    });
    defer result.deinit(testing.allocator);

    try scripted.expectCalls(1);
    try testing.expectEqual(ai.FinishReason.tool_calls, result.finish_reason);
    try testing.expectEqualStrings("search", result.tool_calls[0].tool_name);
    try testing.expectEqualStrings("{\"q\":", result.tool_calls[0].input.string);
}

test "generateText sends every message part" {
    const Check = struct {
        fn check(_: usize, options: CallOptions) anyerror!void {
            try testing.expectEqual(3, options.prompt.len);
            const user = options.prompt[0].content.user;
            try testing.expectEqualStrings("What is this?", user[0].text.text);
            try testing.expectEqualStrings("https://example.com/a.png", user[1].file.data.url);
            try testing.expectEqualStrings("\x89PNG", user[2].file.data.binary);
            try testing.expectEqualStrings("scan", options.prompt[1].content.assistant[0].tool_call.tool_name);
            const output = options.prompt[2].content.tool[0].output;
            try testing.expectEqual(7, output.json.value.asInteger().?);
            try testing.expect(options.seed.? >= 0);
        }
    };
    var scripted = ScriptedModel{ .replies = &.{textReply("A cat")}, .check = Check.check };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var result = try ai.generateText(testing.allocator, .{
        .model = &model,
        .messages = &.{
            .{ .role = .user, .content = .{ .parts = &.{
                .{ .text = .{ .text = "What is this?" } },
                .{ .file = .{ .data = "https://example.com/a.png", .mime_type = "image/png" } },
                .{ .file = .{ .data = "\x89PNG", .mime_type = "image/png" } },
            } } },
            .{ .role = .assistant, .content = .{ .parts = &.{
                .{ .tool_call = .{ .tool_call_id = "1", .tool_name = "scan", .input = .{ .object = .empty } } },
            } } },
            .{ .role = .tool, .content = .{ .parts = &.{
                .{ .tool_result = .{ .tool_call_id = "1", .tool_name = "scan", .output = .{ .integer = 7 } } },
            } } },
        },
        .settings = .{ .seed = std.math.maxInt(u64) },
    });
    defer result.deinit(testing.allocator);
    try scripted.expectCalls(1);

    // A tool message needs to say which call it answers
    try testing.expectError(error.InvalidPrompt, ai.generateText(testing.allocator, .{
        .model = &model,
        .messages = &.{.{ .role = .tool, .content = .{ .text = "7" } }},
    }));
}

test "generateText frees earlier steps when a later one fails" {
    var scripted = ScriptedModel{ .replies = weather_replies[0..1] };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var runs: usize = 0;
    try testing.expectError(error.ModelError, ai.generateText(testing.allocator, .{
        .model = &model,
        .prompt = "Weather?",
        .tools = &.{weather_tool},
        .max_steps = 5,
        .context = &runs,
    }));
    try scripted.expectCalls(2);
}

const StreamLog = struct {
    cancel_on_text: ?*ai.RequestContext = null,
    cancel_on_call: ?*ai.RequestContext = null,
    text: std.ArrayList(u8) = .empty,
    failure: ?anyerror = null,

    fn deinit(self: *StreamLog) void {
        self.text.deinit(testing.allocator);
    }

    fn print(ctx: ?*anyopaque, comptime format: []const u8, args: anytype) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.text.print(testing.allocator, format, args) catch @panic("OOM in test");
    }

    fn onPart(part: ai.StreamPart, ctx: ?*anyopaque) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        if (part == .text_delta) {
            if (self.cancel_on_text) |request| request.cancel();
        }
        if (part == .tool_call_complete) {
            if (self.cancel_on_call) |request| request.cancel();
        }
        switch (part) {
            .@"error" => |err| print(ctx, "<error {s}>", .{err.message}),
            .text_delta => |delta| print(ctx, "{s}", .{delta.text}),
            .tool_call_start => |start| print(ctx, "<start {s}>", .{start.tool_name}),
            .tool_call_delta => |delta| print(ctx, "<args {s}>", .{delta.args_delta}),
            .tool_call_complete => |call| print(ctx, "<call {s}>", .{call.input.object.get("city").?.string}),
            .tool_result => |result| print(ctx, "<result {s}>", .{result.output.string}),
            .step_finish => |step| print(ctx, "<step {t}>", .{step.finish_reason}),
            .finish => |finish| print(ctx, "<finish {d}>", .{finish.total_usage.output_tokens.?}),
            else => {},
        }
    }

    fn onObjectPart(part: ai.generate_object.ObjectStreamPart, ctx: ?*anyopaque) void {
        switch (part) {
            .partial => |delta| print(ctx, "{s}", .{delta.text}),
            .object_update => print(ctx, "<object>", .{}),
            .finish => |finish| print(ctx, "<finish {d}>", .{finish.usage.output_tokens.?}),
            .@"error" => {},
        }
    }

    fn onError(err: anyerror, ctx: ?*anyopaque) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.failure = err;
    }

    fn onComplete(ctx: ?*anyopaque) void {
        print(ctx, "<complete>", .{});
    }
};

const DispatchProbe = struct {
    request: ai.RequestContext,
    runs: usize = 0,

    fn execute(_: std.json.Value, ctx: ?*anyopaque) anyerror!std.json.Value {
        const self: *DispatchProbe = @ptrCast(@alignCast(ctx.?));
        self.runs += 1;
        self.request.cancel();
        return .{ .string = "cancelled" };
    }

    fn tool() ai.ToolDefinition {
        var definition = weather_tool;
        definition.execute = execute;
        return definition;
    }
};

test "generateText stops before local tools on cancellation and between calls in a batch" {
    for ([_]bool{ false, true }) |during_generation| {
        var probe = DispatchProbe{ .request = ai.RequestContext.init(testing.allocator) };
        defer probe.request.deinit();
        var scripted = ScriptedModel{
            .replies = &weather_replies,
            .cancel_on_reply = if (during_generation) &probe.request else null,
        };
        var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
        if (ai.generateText(testing.allocator, .{
            .model = &model,
            .prompt = "Weather?",
            .tools = &.{DispatchProbe.tool()},
            .request_context = &probe.request,
            .context = &probe,
            .max_steps = 1,
        })) |value| {
            var result = value;
            defer result.deinit(testing.allocator);
            return error.ExpectedCancellation;
        } else |err| try testing.expectEqual(@as(anyerror, error.Cancelled), err);
        try testing.expectEqual(@as(usize, if (during_generation) 0 else 1), probe.runs);
        try scripted.expectCalls(1);
    }
}

test "zero steps rejects both text APIs before dispatch and one step makes one call" {
    var scripted = ScriptedModel{ .replies = &.{ textReply("ok"), textReply("ok") } };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var log: StreamLog = .{};
    defer log.deinit();
    const callbacks = ai.StreamCallbacks{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log };

    try testing.expectError(error.MaxStepsExceeded, ai.generateText(testing.allocator, .{ .model = &model, .prompt = "Hi", .max_steps = 0 }));
    try testing.expectError(error.MaxStepsExceeded, ai.streamText(testing.allocator, .{ .model = &model, .prompt = "Hi", .max_steps = 0, .callbacks = callbacks }));
    try scripted.expectCalls(0);
    try testing.expectEqual(0, log.text.items.len);

    var reply = try ai.generateText(testing.allocator, .{ .model = &model, .prompt = "Hi", .max_steps = 1 });
    defer reply.deinit(testing.allocator);
    try scripted.expectCalls(1);
    const stream = try ai.streamText(testing.allocator, .{ .model = &model, .prompt = "Hi", .max_steps = 1, .callbacks = callbacks });
    defer {
        stream.deinit();
        testing.allocator.destroy(stream);
    }
    try scripted.expectCalls(2);
    try testing.expect(ai.generate_text.toGenerateTextResult(stream).isComplete());
}

test "streamText ignores trailing deltas and finish after cancellation or a provider failure" {
    for ([_]bool{ true, false }) |cancel| {
        var request = ai.RequestContext.init(testing.allocator);
        defer request.deinit();
        var scripted = ScriptedModel{ .replies = &.{textReply("ab")}, .fail_stream = !cancel };
        var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
        var log: StreamLog = .{ .cancel_on_text = if (cancel) &request else null };
        defer log.deinit();
        const result = try ai.streamText(testing.allocator, .{
            .model = &model,
            .prompt = "Hi",
            .request_context = &request,
            .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
        });
        defer {
            result.deinit();
            testing.allocator.destroy(result);
        }
        const expected: []const u8 = if (cancel) "a" else "ab";
        try testing.expectEqualStrings(expected, result.getText());
        try testing.expectEqualStrings(expected, log.text.items);
        try testing.expectEqual(@as(?anyerror, if (cancel) error.Cancelled else error.Interrupted), log.failure);
        try testing.expect(!result.is_complete);
        try testing.expect(!ai.generate_text.toGenerateTextResult(result).isComplete());
        try testing.expectEqual(0, result.steps.items.len);
        try scripted.expectCalls(1);
    }
}

test "streamText never dispatches after an error part even when followed by finish" {
    for ([_]u32{ 1, 3 }) |limit| {
        var scripted = ScriptedModel{ .replies = &weather_replies, .emit_error = true };
        var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
        var runs: usize = 0;
        var log: StreamLog = .{};
        defer log.deinit();
        const result = try ai.streamText(testing.allocator, .{
            .model = &model,
            .prompt = "Weather?",
            .tools = &.{weather_tool},
            .context = &runs,
            .max_steps = limit,
            .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
        });
        defer {
            result.deinit();
            testing.allocator.destroy(result);
        }
        try testing.expectEqual(0, runs);
        try scripted.expectCalls(1);
        try testing.expect(!result.is_complete);
        try testing.expectEqual(0, result.steps.items.len);
        try testing.expect(std.mem.endsWith(u8, log.text.items, "<error interrupted><complete>"));
        try testing.expect(!ai.generate_text.toGenerateTextResult(result).isComplete());
    }
}

test "streamText respects cancellation from the part callback or first local tool" {
    for ([_]bool{ true, false }) |during_stream| {
        var probe = DispatchProbe{ .request = ai.RequestContext.init(testing.allocator) };
        defer probe.request.deinit();
        var scripted = ScriptedModel{ .replies = &weather_replies };
        var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
        var log: StreamLog = .{ .cancel_on_call = if (during_stream) &probe.request else null };
        defer log.deinit();
        const result = try ai.streamText(testing.allocator, .{
            .model = &model,
            .prompt = "Weather?",
            .tools = &.{DispatchProbe.tool()},
            .request_context = &probe.request,
            .context = &probe,
            .max_steps = 1,
            .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
        });
        defer {
            result.deinit();
            testing.allocator.destroy(result);
        }
        try testing.expectEqual(@as(usize, if (during_stream) 0 else 1), probe.runs);
        try scripted.expectCalls(1);
        try testing.expectEqual(@as(?anyerror, error.Cancelled), log.failure);
        try testing.expect(!result.is_complete);
        try testing.expectEqual(0, result.steps.items.len);
    }
}

test "streamText runs tools and streams the answer" {
    var scripted = ScriptedModel{
        .replies = &weather_replies,
        .check = checkWeatherCall,
        .stream_metadata = &.{.{ .id = "first", .model_id = "weather-model", .timestamp = 123 }},
    };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var runs: usize = 0;
    var log: StreamLog = .{};
    defer log.deinit();
    const result = try ai.streamText(testing.allocator, .{
        .model = &model,
        .prompt = "Weather?",
        .tools = &.{weather_tool},
        .max_steps = 5,
        .context = &runs,
        .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    });
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }

    try scripted.expectCalls(2);
    try testing.expectEqual(2, runs);
    try testing.expectEqual(null, log.failure);
    try testing.expectEqualStrings("Checking. " ++
        "<start weather><args {\"city\":\"Oslo\"}><call Oslo>" ++
        "<start weather><args {\"city\":\"Rome\"}><call Rome>" ++
        "<result sunny in Oslo><result sunny in Rome><step tool_calls>" ++
        "Oslo and Rome are sunny.<finish 10><complete>", log.text.items);
    try testing.expectEqual(2, result.steps.items.len);
    try testing.expectEqual(10, result.total_usage.output_tokens.?);
    try testing.expectEqual(8, result.steps.items[0].usage.total_tokens.?);
    try testing.expectEqual(8, result.usage.total_tokens.?);
    try testing.expectEqual(16, result.total_usage.total_tokens.?);
    try testing.expectEqual(16, result.totalTokens());
    try testing.expectEqualStrings("Oslo", result.tool_calls.items[0].input.object.get("city").?.string);
    try testing.expectEqual(null, result.steps.items[1].reasoning_text);
    try testing.expectEqualStrings("first", result.steps.items[0].response.id);
    try testing.expectEqualStrings("", result.steps.items[1].response.id);
    try testing.expectEqualStrings("scripted-model", result.steps.items[1].response.model_id);
    try testing.expectEqual(0, result.steps.items[1].response.timestamp);
    try testing.expectEqualStrings("first", result.response.?.id);
}

test "streamText carries provider tool results alongside local tool output" {
    var scripted = ScriptedModel{
        .replies = &mixed_weather_replies,
        .check = checkMixedWeatherCall,
        .stream_metadata = &.{
            .{ .id = "mixed-1", .model_id = "mixed-model-1", .timestamp = 100 },
            .{ .id = "mixed-2", .model_id = "mixed-model-2", .timestamp = 200 },
        },
    };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var runs: usize = 0;
    var log: StreamLog = .{};
    defer log.deinit();
    const result = try ai.streamText(testing.allocator, .{
        .model = &model,
        .prompt = "Weather in Oslo and Rome?",
        .tools = &.{ weather_tool, provider_weather_tool },
        .max_steps = 2,
        .context = &runs,
        .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    });
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }

    try scripted.expectCalls(2);
    try testing.expectEqual(null, log.failure);
    try testing.expectEqual(1, runs);
    try testing.expectEqualStrings("Oslo is sunny and Rome is rainy.", result.getText());
    try testing.expectEqualStrings("Check both. Summarize.", result.getReasoningText().?);
    try testing.expectEqual(2, result.steps.items.len);
    const first = result.steps.items[0];
    const second = result.steps.items[1];
    try expectMixedWeatherResults(first.tool_results);
    try expectMixedWeatherResults(result.tool_results.items);
    try testing.expectEqual(0, second.tool_results.len);
    try testing.expectEqualStrings("Check both. ", first.reasoning_text.?);
    try testing.expectEqualStrings("Summarize.", second.reasoning_text.?);
    try testing.expectEqualStrings("mixed-1", first.response.id);
    try testing.expectEqualStrings("mixed-model-1", first.response.model_id);
    try testing.expectEqual(100, first.response.timestamp);
    try testing.expectEqualStrings("mixed-2", second.response.id);
    try testing.expectEqualStrings("mixed-model-2", second.response.model_id);
    try testing.expectEqual(200, second.response.timestamp);
    try testing.expectEqualStrings("mixed-2", result.response.?.id);
}

test "streamText keeps the final provider tool result when no local tool runs" {
    var scripted = ScriptedModel{ .replies = &.{
        &.{
            provider_weather_call,
            .{ .tool_result = .{
                .tool_call_id = "provider-call",
                .tool_name = "forecast",
                .result = .{ .string = "pending" },
                .preliminary = true,
            } },
            provider_weather_result,
        },
    } };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var log: StreamLog = .{};
    defer log.deinit();
    const result = try ai.streamText(testing.allocator, .{
        .model = &model,
        .prompt = "Weather in Rome?",
        .tools = &.{provider_weather_tool},
        .max_steps = 2,
        .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    });
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }

    try scripted.expectCalls(1);
    try testing.expectEqual(null, log.failure);
    try testing.expectEqualStrings("<start forecast><args {\"city\":\"Rome\"}><call Rome>" ++
        "<result rain in Rome><finish 5><complete>", log.text.items);
    try testing.expectEqual(1, result.steps.items.len);
    const step = result.steps.items[0];
    try testing.expectEqual(1, step.tool_results.len);
    try testing.expectEqual(2, step.content.len);
    try testing.expectEqualStrings("provider-call", step.content[1].tool_result.tool_call_id);
    try testing.expectEqualStrings("rain in Rome", step.content[1].tool_result.output.string);
}

test "generateObject uses messages and owns its text" {
    const Check = struct {
        fn check(_: usize, options: CallOptions) anyerror!void {
            try testing.expectEqual(2, options.prompt.len);
            try testing.expectEqualStrings("List users", options.prompt[1].content.user[0].text.text);
            try testing.expectEqual(5, options.top_k.?);
        }
    };
    var scripted = ScriptedModel{ .replies = &.{textReply("Here: [{\"n\":\"]\"},{\"n\":\"b\"}] ok")}, .check = Check.check };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var result = try ai.generateObject(testing.allocator, .{
        .model = &model,
        .schema = .{ .json_schema = .{ .object = .empty } },
        .messages = &.{.{ .role = .user, .content = .{ .text = "List users" } }},
        .settings = .{ .top_k = 5 },
    });
    defer result.deinit();
    try scripted.expectCalls(1);
    try testing.expectEqual(8, result.usage.total_tokens.?);
    try testing.expectEqual(2, result.object.array.items.len);
    try testing.expectEqualStrings("]", result.object.array.items[0].object.get("n").?.string);
    try testing.expect(std.mem.startsWith(u8, result.raw_text, "Here: "));
}

test "generateObject rejects output that was cut off" {
    var scripted = ScriptedModel{ .replies = &.{textReply("{\"a\":{\"b\":1},\"c\":")} };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    try testing.expectError(error.ParseError, ai.generateObject(testing.allocator, .{
        .model = &model,
        .schema = .{ .json_schema = .{ .object = .empty } },
        .prompt = "Go",
    }));
}

test "streamObject streams the model output" {
    var scripted = ScriptedModel{ .replies = &.{ textReply("{\"a\":{}}"), textReply("no") } };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var log: StreamLog = .{};
    defer log.deinit();
    var options = ai.StreamObjectOptions{
        .model = &model,
        .schema = .{ .json_schema = .{ .object = .empty } },
        .prompt = "Go",
        .callbacks = .{ .on_part = StreamLog.onObjectPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    };
    const result = try ai.streamObject(testing.allocator, options);
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }
    try testing.expectEqualStrings("{\"a\":{}}<object><finish 5><complete>", log.text.items);
    try testing.expect(result.is_complete);
    try testing.expectEqual(8, result.usage.total_tokens.?);
    try testing.expect(result.getObject().?.object.contains("a"));

    // Output without an object is a failure, not an empty object
    options.prompt = "Again";
    const failed = try ai.streamObject(testing.allocator, options);
    defer {
        failed.deinit();
        testing.allocator.destroy(failed);
    }
    try testing.expectEqual(error.ParseError, log.failure.?);
    try testing.expectEqual(null, failed.getObject());
    try scripted.expectCalls(2);
}

test "generateImage forwards the size and encodes binary images" {
    const Mock = struct {
        size: ?provider_types.ImageModelV3CallOptions.ImageSize = null,

        const ImageModelV3 = provider_types.ImageModelV3;
        pub fn getProvider(_: *const @This()) []const u8 {
            return "mock";
        }
        pub fn getModelId(_: *const @This()) []const u8 {
            return "mock-image";
        }
        pub fn getMaxImagesPerCall(_: *const @This(), callback: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
            callback(ctx, null);
        }
        pub fn doGenerate(
            self: *@This(),
            options: provider_types.ImageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, ImageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            self.size = options.size;
            callback(ctx, .{ .success = .{
                .images = .{ .binary = &.{ "one", "two" } },
                .response = .{ .timestamp = 0, .model_id = "mock-image" },
            } });
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{};
    var model = provider_types.asImageModel(Mock, &mock);
    const result = try ai.generateImage(arena.allocator(), .{
        .model = &model,
        .prompt = "A cat",
        .size = .{ .preset = .wide },
        .seed = std.math.maxInt(u64),
    });
    try testing.expectEqual(1792, mock.size.?.width);
    try testing.expectEqual(1024, mock.size.?.height);
    try testing.expectEqualStrings("two", try result.images[1].getData(arena.allocator()));

    const malformed = ai.generate_image.GeneratedImage{ .base64 = "ab*d" };
    try testing.expectError(error.InvalidBase64, malformed.getData(testing.allocator));
}

test "generateSpeech decodes base64 and streamSpeech delivers the audio" {
    const Mock = struct {
        const SpeechModelV3 = provider_types.SpeechModelV3;
        pub fn getProvider(_: *const @This()) []const u8 {
            return "mock";
        }
        pub fn getModelId(_: *const @This()) []const u8 {
            return "mock-tts";
        }
        pub fn doGenerate(
            _: *const @This(),
            options: provider_types.SpeechModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, SpeechModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            if (!std.mem.eql(u8, options.output_format orelse "", "wav")) {
                return callback(ctx, .{ .failure = error.WrongFormat });
            }
            callback(ctx, .{ .success = .{
                .audio = .{ .base64 = "YXVkaW8=" },
                .response = .{ .timestamp = 0, .model_id = "mock-tts" },
            } });
        }
    };
    var mock: Mock = .{};
    var model = provider_types.asSpeechModel(Mock, &mock);
    var result = try ai.generateSpeech(testing.allocator, .{ .model = &model, .text = "Hi", .format = .wav });
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("audio", result.audio.data);

    const Chunks = struct {
        fn onChunk(data: []const u8, ctx: ?*anyopaque) void {
            StreamLog.print(ctx, "{s}", .{data});
        }
    };
    var log: StreamLog = .{};
    defer log.deinit();
    try ai.generate_speech.streamSpeech(testing.allocator, .{
        .model = &model,
        .text = "Hi",
        .format = .wav,
        .callbacks = .{ .on_chunk = Chunks.onChunk, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    });
    try testing.expectEqualStrings("audio<complete>", log.text.items);
}

test "transcribe reads files and returns segments" {
    const Mock = struct {
        audio_len: usize = 0,
        media_type: []const u8 = "",
        saw_options: bool = false,

        const TranscriptionModelV3 = provider_types.TranscriptionModelV3;
        pub fn getProvider(_: *const @This()) []const u8 {
            return "mock";
        }
        pub fn getModelId(_: *const @This()) []const u8 {
            return "mock-stt";
        }
        pub fn doGenerate(
            self: *@This(),
            options: provider_types.TranscriptionModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, TranscriptionModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            self.audio_len = options.audio.binary.len;
            self.media_type = options.media_type;
            if (options.provider_options) |opts| {
                self.saw_options = std.mem.eql(u8, opts.get("language").?.string, "fr") and
                    std.mem.eql(u8, opts.get("prompt").?.string, "Bonjour") and
                    std.mem.eql(u8, opts.get("timestamps").?.string, "word") and
                    opts.get("temperature").?.float == 0.25 and
                    opts.get("diarization").?.bool and
                    opts.get("max_speakers").?.integer == 2 and
                    opts.get("extra").?.object.get("flag").?.bool;
            }
            callback(ctx, .{ .success = .{
                .text = "hello",
                .segments = &.{.{ .text = "hello", .start_second = 0.5, .end_second = 1.5 }},
                .response = .{ .timestamp = 0, .model_id = "mock-stt" },
            } });
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "speech.wav", .data = "RIFF" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/speech.wav", .{tmp.sub_path});
    defer testing.allocator.free(path);

    var mock: Mock = .{};
    var model = provider_types.asTranscriptionModel(Mock, &mock);
    const custom = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"language\":\"de\",\"extra\":{\"flag\":true}}", .{});
    defer custom.deinit();
    var result = try ai.transcribe(testing.allocator, .{
        .model = &model,
        .audio = .{ .file = path },
        .language = "fr",
        .prompt = "Bonjour",
        .timestamps = .word,
        .diarization = true,
        .max_speakers = 2,
        .temperature = 0.25,
        .provider_options = custom.value,
    });
    defer result.deinit(testing.allocator);
    try testing.expect(mock.saw_options);
    try testing.expectEqualStrings("de", custom.value.object.get("language").?.string);
    try testing.expectEqual(4, mock.audio_len);
    try testing.expectEqualStrings("audio/wav", mock.media_type);
    try testing.expectEqual(1.5, result.segments.?[0].end);

    try testing.expectError(error.InvalidAudio, ai.transcribe(testing.allocator, .{ .model = &model, .audio = .{ .file = "missing.mp3" } }));
    try testing.expectError(error.UnsupportedFormat, ai.transcribe(testing.allocator, .{ .model = &model, .audio = .{ .url = "https://example.com/a.mp3" } }));
}

test "SRT skips malformed and incomplete cues without losing valid neighbors" {
    try testing.checkAllAllocationFailures(testing.allocator, checkSrt, .{});
}

fn checkSrt(allocator: std.mem.Allocator) !void {
    const input = "1\r\n00:00:00,000 --> 00:00:01,001\r\nFirst\r\nline\r\n\r\n" ++
        "2\n00:60:00,000 --> 01:00:01,000\nBad minute\n\n" ++
        "3\n00:00:03,000 --> 00:00:01,000\nBackwards\n\n" ++
        "4\n00:00:04,000 --> 00:00:05,000\n\n" ++
        "5\n00:00:00,000 --> 00:00:05.000\nBad separator\n\n" ++
        "6\nbad timing\ntext\n\n" ++
        "7\n00:00:09,123 --> 00:00:10,000\nLast\n\n8";
    const cues = try ai.transcribe_mod.parseSrt(allocator, input);
    defer {
        for (cues) |cue| allocator.free(cue.text);
        allocator.free(cues);
    }
    try testing.expectEqual(2, cues.len);
    try testing.expectEqualStrings("First line", cues[0].text);
    try testing.expectEqual(1.001, cues[0].end);
    try testing.expectEqual(9.123, cues[1].start);
    try testing.expectEqualStrings("Last", cues[1].text);
}

test "embeddings validate response counts, release partial batches and stop on cancellation" {
    const Mock = struct {
        calls: usize = 0,
        response_count: ?usize = null,
        cancel_on_call: ?*ai.RequestContext = null,

        const EmbeddingModelV3 = provider_types.EmbeddingModelV3;
        pub fn getProvider(_: *const @This()) []const u8 {
            return "mock";
        }
        pub fn getModelId(_: *const @This()) []const u8 {
            return "mock-embed";
        }
        pub fn getMaxEmbeddingsPerCall(_: *const @This(), callback: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
            callback(ctx, 2);
        }
        pub fn getSupportsParallelCalls(_: *const @This(), callback: *const fn (?*anyopaque, bool) void, ctx: ?*anyopaque) void {
            callback(ctx, false);
        }
        pub fn doEmbed(
            self: *@This(),
            options: provider_types.EmbeddingModelCallOptions,
            allocator: std.mem.Allocator,
            callback: *const fn (?*anyopaque, EmbeddingModelV3.EmbedResult) void,
            ctx: ?*anyopaque,
        ) void {
            self.calls += 1;
            if (self.calls == 2) return callback(ctx, .{ .failure = error.Unavailable });
            if (self.cancel_on_call) |request| request.cancel();
            const embeddings = allocator.alloc([]const f32, self.response_count orelse options.values.len) catch @panic("OOM in test");
            for (embeddings) |*embedding| embedding.* = allocator.dupe(f32, &.{ 1, 2 }) catch @panic("OOM in test");
            callback(ctx, .{ .success = .{ .embeddings = embeddings } });
        }
    };
    var mock: Mock = .{};
    var model = provider_types.asEmbeddingModel(Mock, &mock);
    try testing.expectError(error.ModelError, ai.embedMany(testing.allocator, .{ .model = &model, .values = &.{ "a", "b", "c" } }));
    try testing.expectEqual(2, mock.calls);

    mock = .{ .response_count = 1 };
    try testing.expectError(error.ModelError, ai.embedMany(testing.allocator, .{ .model = &model, .values = &.{ "a", "b" } }));

    for ([_]usize{ 0, 2 }) |count| {
        mock = .{ .response_count = count };
        try testing.expectError(error.ModelError, ai.embed(testing.allocator, .{ .model = &model, .value = "a" }));
    }

    var request = ai.RequestContext.init(testing.allocator);
    defer request.deinit();
    mock = .{ .cancel_on_call = &request };
    try testing.expectError(error.Cancelled, ai.embedMany(testing.allocator, .{
        .model = &model,
        .values = &.{ "a", "b", "c" },
        .request_context = &request,
    }));
    try testing.expectEqual(1, mock.calls);
}

test "nonfinite tool schemas are invalid prompts and never reach a provider" {
    var scripted = ScriptedModel{ .replies = &weather_replies };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    for ([_]std.json.Value{ .{ .float = std.math.inf(f64) }, .{ .number_string = "1e9999" } }) |value| {
        var tool = weather_tool;
        tool.parameters = value;
        try testing.expectError(error.InvalidPrompt, ai.generateText(testing.allocator, .{
            .model = &model,
            .prompt = "Weather?",
            .tools = &.{tool},
        }));
    }
    try scripted.expectCalls(0);
}

test "structured generation validates nested values before returning or finishing" {
    const schema = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"type":"object","required":["names"],"additionalProperties":false,
        \\ "properties":{"names":{"type":"array","items":{"type":"string","minLength":1}}}}
    , .{});
    defer schema.deinit();
    const valid = textReply("{\"names\":[\"Ada\"]}");
    const wrong = textReply("{\"names\":[42]}");
    var scripted = ScriptedModel{ .replies = &.{ textReply("{}"), wrong, valid, wrong, valid } };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    const options = ai.GenerateObjectOptions{
        .model = &model,
        .schema = .{ .json_schema = schema.value },
        .prompt = "List names",
    };
    try testing.expect(!ai.generate_object.validateAgainstSchema(.{ .object = .empty }, schema.value));
    try testing.expectError(error.ValidationError, ai.generateObject(testing.allocator, options));
    try testing.expectError(error.ValidationError, ai.generateObject(testing.allocator, options));
    var result = try ai.generateObject(testing.allocator, options);
    defer result.deinit();
    try testing.expect(ai.generate_object.validateAgainstSchema(result.object, schema.value));

    var log: StreamLog = .{};
    defer log.deinit();
    const stream_options = ai.StreamObjectOptions{
        .model = &model,
        .schema = options.schema,
        .prompt = options.prompt,
        .callbacks = .{ .on_part = StreamLog.onObjectPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    };
    const failed = try ai.streamObject(testing.allocator, stream_options);
    defer {
        failed.deinit();
        testing.allocator.destroy(failed);
    }
    try testing.expectEqual(error.ValidationError, log.failure.?);
    try testing.expectEqualStrings("{\"names\":[42]}<object><complete>", log.text.items);
    try testing.expect(failed.getObject() == null and !failed.is_complete);

    log.text.clearRetainingCapacity();
    log.failure = null;
    const success = try ai.streamObject(testing.allocator, stream_options);
    defer {
        success.deinit();
        testing.allocator.destroy(success);
    }
    try testing.expectEqual(null, log.failure);
    try testing.expectEqualStrings("{\"names\":[\"Ada\"]}<object><finish 5><complete>", log.text.items);
    try testing.expect(success.getObject() != null and success.is_complete);
    try scripted.expectCalls(5);
}

test "structured generation rejects invalid and unsupported schemas before dispatch" {
    var scripted = ScriptedModel{ .replies = &.{} };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var log: StreamLog = .{};
    defer log.deinit();
    for ([_][]const u8{
        "[]",
        "{\"type\":\"unknown\"}",
        "{\"required\":true}",
        "{\"properties\":{\"optional\":{\"unknown\":1}}}",
    }) |text| {
        const schema = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
        defer schema.deinit();
        try testing.expectError(error.InvalidSchema, ai.generateObject(testing.allocator, .{
            .model = &model,
            .prompt = "Go",
            .schema = .{ .json_schema = schema.value },
        }));
        try testing.expectError(error.InvalidSchema, ai.streamObject(testing.allocator, .{
            .model = &model,
            .prompt = "Go",
            .schema = .{ .json_schema = schema.value },
            .callbacks = .{ .on_part = StreamLog.onObjectPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
        }));
    }
    try scripted.expectCalls(0);
    try testing.expectEqual(null, log.failure);
    try testing.expectEqualStrings("", log.text.items);
}

test "object generation uses JSON format and forwards schema metadata" {
    const Check = struct {
        fn check(_: usize, o: CallOptions) !void {
            try testing.expect(o.response_format == .json);
            const format = o.response_format.json;
            try testing.expect(format.schema.? == .object);
            try testing.expectEqualStrings("person", format.name.?);
            try testing.expectEqualStrings("A user", format.description.?);
            try testing.expect(o.tools == null);
        }
    };
    var scripted = ScriptedModel{ .replies = &.{textReply("{}")}, .check = Check.check };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var result = try ai.generateObject(testing.allocator, .{
        .model = &model,
        .schema = .{ .json_schema = .{ .object = .empty }, .name = "person", .description = "A user" },
        .prompt = "Go",
        .mode = .json,
    });
    defer result.deinit();
    try scripted.expectCalls(1);
}

test "tool mode requires exactly the requested call and reads its arguments instead of prose" {
    const Check = struct {
        fn check(_: usize, o: CallOptions) !void {
            try testing.expect(o.tools != null);
            try testing.expectEqual(1, o.tools.?.len);
            const tool = o.tools.?[0].function;
            try testing.expectEqualStrings("forecast", tool.name);
            try testing.expectEqualStrings("City request", tool.description.?);
            try testing.expect(tool.input_schema == .object);
            try testing.expectEqualStrings("forecast", o.tool_choice.?.tool.tool_name);
        }
    };
    const call: Content = .{ .tool_call = .{ .tool_call_id = "1", .tool_name = "forecast", .input = "{\"city\":\"Rome\"}" } };
    const wrong: Content = .{ .tool_call = .{ .tool_call_id = "2", .tool_name = "other", .input = "{}" } };
    const prose: Content = .{ .text = .{ .text = "{}" } };
    var scripted = ScriptedModel{ .replies = &.{ &.{ prose, call }, &.{wrong}, &.{ call, call }, &.{prose}, &.{ prose, call }, &.{wrong} }, .check = Check.check };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    const options = ai.GenerateObjectOptions{
        .model = &model,
        .schema = .{ .json_schema = .{ .object = .empty }, .name = "original", .description = "old" },
        .schema_name = "forecast",
        .schema_description = "City request",
        .prompt = "Go",
        .mode = .tool,
    };
    var result = try ai.generateObject(testing.allocator, options);
    defer result.deinit();
    try testing.expect(result.object.object.contains("city"));
    try testing.expectEqualStrings("Rome", result.object.object.get("city").?.string);
    try testing.expectEqualStrings(call.tool_call.input, result.raw_text);
    for (0..3) |_| try testing.expectError(error.ParseError, ai.generateObject(testing.allocator, options));
    var log: StreamLog = .{};
    defer log.deinit();
    const streaming = ai.StreamObjectOptions{
        .model = &model,
        .schema = .{ .json_schema = .{ .object = .empty }, .name = "forecast", .description = "City request" },
        .prompt = "Go",
        .mode = .tool,
        .callbacks = .{ .on_part = StreamLog.onObjectPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    };
    const streamed = try ai.streamObject(testing.allocator, streaming);
    defer {
        streamed.deinit();
        testing.allocator.destroy(streamed);
    }
    try testing.expect(streamed.getObject() != null and streamed.getObject().?.object.contains("city"));
    try testing.expectEqualStrings("Rome", streamed.getObject().?.object.get("city").?.string);
    try testing.expectEqualStrings(call.tool_call.input, streamed.raw_text.items);
    const failed = try ai.streamObject(testing.allocator, streaming);
    defer {
        failed.deinit();
        testing.allocator.destroy(failed);
    }
    try testing.expectEqual(error.ParseError, log.failure.?);
    try testing.expect(failed.getObject() == null);
    try scripted.expectCalls(6);
}

test "image options and output formats survive the model boundary" {
    const Model = struct {
        calls: usize = 0,
        received: bool = false,
        const Image = provider_types.ImageModelV3;
        pub fn getProvider(_: *const @This()) []const u8 {
            return "mock.image";
        }
        pub fn getModelId(_: *const @This()) []const u8 {
            return "mock-1";
        }
        pub fn getMaxImagesPerCall(_: *const @This(), cb: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
            cb(ctx, 1);
        }
        pub fn doGenerate(self: *@This(), opts: provider_types.ImageModelV3CallOptions, _: std.mem.Allocator, cb: *const fn (?*anyopaque, Image.GenerateResult) void, ctx: ?*anyopaque) void {
            self.calls += 1;
            if (opts.provider_options) |all| {
                if (all.get("mock")) |v| {
                    self.received = std.mem.eql(u8, "hd", v.get("quality").?.string) and
                        std.mem.eql(u8, "vivid", v.get("style").?.string) and
                        std.mem.eql(u8, "fog", v.get("negative_prompt").?.string) and
                        v.get("scale").?.integer == 6 and all.contains("other");
                }
            }
            cb(ctx, .{ .success = .{
                .images = if (self.calls == 1) .{ .binary = &.{"RIFF1234WEBP"} } else .{ .base64 = &.{"/9j/AA=="} },
                .response = .{ .timestamp = 1, .model_id = "mock-1" },
            } });
        }
    };
    var mock = Model{};
    var model = provider_types.asImageModel(Model, &mock);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.TooManyImages, ai.generateImage(a, .{ .model = &model, .prompt = "cat", .n = 2 }));
    try testing.expectEqual(0, mock.calls);
    const parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"mock":{"scale":6},"other":{"enabled":true}}
    , .{});
    const first = try ai.generateImage(a, .{ .model = &model, .prompt = "cat", .negative_prompt = "fog", .quality = .hd, .style = .vivid, .provider_options = parsed.value });
    try testing.expect(mock.received);
    try testing.expectEqualStrings("image/webp", first.images[0].mime_type);
    try testing.expectEqualStrings("RIFF1234WEBP", try first.images[0].getData(a));
    const second = try ai.generateImage(a, .{ .model = &model, .prompt = "cat" });
    try testing.expectEqualStrings("image/jpeg", second.images[0].mime_type);
    try testing.expectEqualStrings("/9j/AA==", second.images[0].base64.?);
}

test "generateText retries only opted-in transient failures and resets diagnostics" {
    var scripted = ScriptedModel{ .replies = &.{ &.{}, &.{}, textReply("ok") }, .initial_failures = &.{ 429, 503 } };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var diag: provider_types.ErrorDiagnostic = .{};
    var opts: ai.GenerateTextOptions = .{ .model = &model, .prompt = "Go", .error_diagnostic = &diag };
    try testing.expectError(error.ModelError, ai.generateText(testing.allocator, opts));
    try scripted.expectCalls(1);
    try testing.expectEqual(429, diag.status_code.?);
    scripted.calls = 0;
    opts.retry_policy = .{ .max_retries = 2, .initial_delay_ms = 0 };
    var result = try ai.generateText(testing.allocator, opts);
    defer result.deinit(testing.allocator);
    try scripted.expectCalls(3);
    try testing.expect(diag.status_code == null);
    try testing.expectEqualStrings("ok", result.text);
    try testing.expectEqual(1, result.steps.len);

    scripted.calls = 0;
    opts.retry_policy.?.max_retries = 1;
    try testing.expectError(error.ModelError, ai.generateText(testing.allocator, opts));
    try scripted.expectCalls(2);
    try testing.expectEqual(503, diag.status_code.?);
    scripted.calls = 0;
    opts.error_diagnostic = null;
    opts.retry_policy.?.retry_on_rate_limit = false;
    try testing.expectError(error.ModelError, ai.generateText(testing.allocator, opts));
    try scripted.expectCalls(1);
    scripted.calls = 0;
    scripted.initial_failures = &.{400};
    opts.retry_policy = null;
    opts.max_retries = 2;
    try testing.expectError(error.ModelError, ai.generateText(testing.allocator, opts));
    try scripted.expectCalls(1);
}

test "generateText retry budget works without an external diagnostic and honors cancellation" {
    var scripted = ScriptedModel{ .replies = &.{ &.{}, textReply("ok") }, .initial_failures = &.{503} };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    var options: ai.GenerateTextOptions = .{ .model = &model, .prompt = "Go", .max_retries = 1 };
    var result = try ai.generateText(testing.allocator, options);
    defer result.deinit(testing.allocator);
    try scripted.expectCalls(2);
    try testing.expectEqualStrings("ok", result.text);
    var ctx = ai.RequestContext.init(testing.allocator);
    defer ctx.deinit();
    options.request_context = &ctx;
    scripted.cancel_on_reply = &ctx;
    scripted.calls = 0;
    try testing.expectError(error.Cancelled, ai.generateText(testing.allocator, options));
    try scripted.expectCalls(1);
}

test "cancellation wins over a simultaneous provider failure even without retry budget" {
    var request = ai.RequestContext.init(testing.allocator);
    defer request.deinit();
    var scripted = ScriptedModel{ .replies = &.{}, .initial_failures = &.{503}, .cancel_on_reply = &request };
    var model = provider_types.asLanguageModel(ScriptedModel, &scripted);
    try testing.expectError(error.Cancelled, ai.generateText(testing.allocator, .{
        .model = &model,
        .prompt = "Go",
        .request_context = &request,
    }));
    try scripted.expectCalls(1);

    var stream_request = ai.RequestContext.init(testing.allocator);
    defer stream_request.deinit();
    scripted.cancel_on_reply = &stream_request;
    var log: StreamLog = .{};
    defer log.deinit();
    const result = try ai.streamText(testing.allocator, .{
        .model = &model,
        .prompt = "Go",
        .request_context = &stream_request,
        .callbacks = .{ .on_part = StreamLog.onPart, .on_error = StreamLog.onError, .on_complete = StreamLog.onComplete, .context = &log },
    });
    defer {
        result.deinit();
        testing.allocator.destroy(result);
    }
    try scripted.expectCalls(2);
    try testing.expectEqual(@as(?anyerror, error.Cancelled), log.failure);
    try testing.expect(!result.is_complete);
}
