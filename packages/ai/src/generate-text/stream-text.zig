const std = @import("std");
const generate_text = @import("generate-text.zig");
const provider_types = @import("provider");
const model_call = @import("model-call.zig");

const LanguageModelV3 = provider_types.LanguageModelV3;
const FinishReason = generate_text.FinishReason;
const LanguageModelUsage = generate_text.LanguageModelUsage;
const ToolCall = generate_text.ToolCall;
const ToolResult = generate_text.ToolResult;
const ContentPart = generate_text.ContentPart;
const ResponseMetadata = generate_text.ResponseMetadata;
const StepResult = generate_text.StepResult;
const CallSettings = generate_text.CallSettings;
const Message = generate_text.Message;
const ToolDefinition = generate_text.ToolDefinition;
const ToolChoice = generate_text.ToolChoice;

/// Stream part types emitted during streaming
pub const StreamPart = union(enum) {
    /// Text delta
    text_delta: TextDelta,

    /// Reasoning delta
    reasoning_delta: ReasoningDelta,

    /// Tool call start
    tool_call_start: ToolCallStart,

    /// Tool call delta (streaming arguments)
    tool_call_delta: ToolCallDelta,

    /// Tool call complete
    tool_call_complete: ToolCall,

    /// Tool result
    tool_result: ToolResult,

    /// Step finished and another one follows
    step_finish: StepFinish,

    /// Stream finished
    finish: StreamFinish,

    /// Error occurred
    @"error": StreamError,
};

pub const TextDelta = struct {
    text: []const u8,
};

pub const ReasoningDelta = struct {
    text: []const u8,
};

pub const ToolCallStart = struct {
    tool_call_id: []const u8,
    tool_name: []const u8,
};

pub const ToolCallDelta = struct {
    tool_call_id: []const u8,
    args_delta: []const u8,
};

pub const StepFinish = struct {
    finish_reason: FinishReason,
    usage: LanguageModelUsage,
    step_type: StepType,
};

pub const StepType = enum {
    initial,
    tool_result,
    @"continue",
};

pub const StreamFinish = struct {
    finish_reason: FinishReason,
    usage: LanguageModelUsage,
    total_usage: LanguageModelUsage,
};

pub const StreamError = struct {
    message: []const u8,
    code: ?[]const u8 = null,
};

/// Callbacks for streaming text generation
pub const StreamCallbacks = struct {
    /// Called for each stream part
    on_part: *const fn (part: StreamPart, context: ?*anyopaque) void,

    /// Called when an error occurs
    on_error: *const fn (err: anyerror, context: ?*anyopaque) void,

    /// Called when streaming completes
    on_complete: *const fn (context: ?*anyopaque) void,

    /// User context passed to callbacks
    context: ?*anyopaque = null,
};

/// Options for streamText
pub const StreamTextOptions = struct {
    /// The language model to use
    model: *LanguageModelV3,

    /// System prompt
    system: ?[]const u8 = null,

    /// Simple text prompt (use this OR messages, not both)
    prompt: ?[]const u8 = null,

    /// Conversation messages (use this OR prompt, not both)
    messages: ?[]const Message = null,

    /// Available tools
    tools: ?[]const ToolDefinition = null,

    /// Tool choice strategy
    tool_choice: ToolChoice = .auto,

    /// Call settings
    settings: CallSettings = .{},

    /// Maximum number of steps for tool use loops
    max_steps: u32 = 1,

    /// Reserved for compatibility. Streaming requests are not retried.
    max_retries: u32 = 2,

    /// Context passed to tool execution
    context: ?*anyopaque = null,

    /// Stream callbacks
    callbacks: StreamCallbacks,

    /// Request context for timeout/cancellation
    request_context: ?*const @import("../context.zig").RequestContext = null,

    /// Reserved for compatibility. Streaming requests are not retried.
    retry_policy: ?@import("../retry.zig").RetryPolicy = null,

    /// Error diagnostic out-parameter for rich error context on failure.
    error_diagnostic: ?*provider_types.ErrorDiagnostic = null,
};

/// Result handle for streaming text generation
pub const StreamTextResult = struct {
    allocator: std.mem.Allocator,
    options: StreamTextOptions,

    /// The accumulated text so far
    text: std.ArrayList(u8),

    /// The accumulated reasoning text
    reasoning_text: std.ArrayList(u8),

    /// Tool calls collected
    tool_calls: std.ArrayList(ToolCall),

    /// Tool results collected
    tool_results: std.ArrayList(ToolResult),

    /// Steps completed
    steps: std.ArrayList(StepResult),

    /// Current finish reason
    finish_reason: ?FinishReason = null,

    /// Current usage
    usage: LanguageModelUsage = .{},

    /// Total usage across all steps
    total_usage: LanguageModelUsage = .{},

    /// Latest response metadata supplied by the provider
    response: ?ResponseMetadata = null,

    /// Whether streaming is complete
    is_complete: bool = false,

    /// Owns tool calls, tool results, steps and response metadata of the stream
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator, options: StreamTextOptions) StreamTextResult {
        return .{
            .allocator = allocator,
            .options = options,
            .text = std.ArrayList(u8).empty,
            .reasoning_text = std.ArrayList(u8).empty,
            .tool_calls = std.ArrayList(ToolCall).empty,
            .tool_results = std.ArrayList(ToolResult).empty,
            .steps = std.ArrayList(StepResult).empty,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *StreamTextResult) void {
        self.text.deinit(self.allocator);
        self.reasoning_text.deinit(self.allocator);
        self.tool_calls.deinit(self.allocator);
        self.tool_results.deinit(self.allocator);
        self.steps.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Get the accumulated text
    pub fn getText(self: *const StreamTextResult) []const u8 {
        return self.text.items;
    }

    /// Get the accumulated reasoning text
    pub fn getReasoningText(self: *const StreamTextResult) ?[]const u8 {
        if (self.reasoning_text.items.len == 0) return null;
        return self.reasoning_text.items;
    }

    /// Check if streaming completed normally
    pub fn isStreamComplete(self: *const StreamTextResult) bool {
        if (self.finish_reason) |reason| {
            return reason == .stop or reason == .tool_calls;
        }
        return false;
    }

    /// Get total token count (input + output)
    pub fn totalTokens(self: *const StreamTextResult) u64 {
        return (self.total_usage.input_tokens orelse 0) +
            (self.total_usage.output_tokens orelse 0);
    }

    /// Check if there are any tool calls
    pub fn hasToolCalls(self: *const StreamTextResult) bool {
        return self.tool_calls.items.len > 0;
    }

    /// Process a stream part (internal use)
    pub fn processPart(self: *StreamTextResult, part: StreamPart) !void {
        switch (part) {
            .text_delta => |delta| {
                try self.text.appendSlice(self.allocator, delta.text);
            },
            .reasoning_delta => |delta| {
                try self.reasoning_text.appendSlice(self.allocator, delta.text);
            },
            .tool_call_complete => |tool_call| {
                try self.tool_calls.append(self.allocator, tool_call);
            },
            .tool_result => |result| {
                try self.tool_results.append(self.allocator, result);
            },
            .step_finish => |step| {
                self.usage = step.usage;
                self.total_usage = self.total_usage.add(step.usage);
            },
            .finish => |finish| {
                self.finish_reason = finish.finish_reason;
                self.usage = finish.usage;
                self.total_usage = finish.total_usage;
                self.is_complete = true;
            },
            else => {},
        }
    }
};

/// Error types for stream text
pub const StreamTextError = error{
    ModelError,
    NetworkError,
    InvalidPrompt,
    ToolExecutionError,
    MaxStepsExceeded,
    Cancelled,
    OutOfMemory,
};

/// Collects one model call into the result and forwards it to the user callbacks
const StepBridge = struct {
    result: *StreamTextResult,
    callbacks: StreamCallbacks,
    content: std.ArrayList(ContentPart) = .empty,
    warnings: ?[]const []const u8 = null,
    text_start: usize,
    reasoning_start: usize,
    finish: ?@FieldType(provider_types.LanguageModelV3StreamPart, "finish") = null,
    response: ?ResponseMetadata = null,
    state: enum { active, error_part, failed } = .active,
    completed: bool = false,

    fn stopped(self: *StepBridge) bool {
        if (self.state != .active) return true;
        if (self.result.options.request_context) |request| {
            if (request.isDone()) {
                self.fail(error.Cancelled);
                return true;
            }
        }
        return false;
    }

    fn emit(self: *StepBridge, part: StreamPart) void {
        if (self.stopped()) return;
        self.result.processPart(part) catch |err| return self.fail(err);
        self.callbacks.on_part(part, self.callbacks.context);
    }

    fn fail(self: *StepBridge, err: anyerror) void {
        if (self.state != .active) return;
        self.state = .failed;
        self.callbacks.on_error(err, self.callbacks.context);
    }

    // Coalesce consecutive deltas without borrowing the growable stream buffers.
    fn flush(self: *StepBridge, comptime kind: enum { text, reasoning }) !void {
        const start = if (kind == .text) &self.text_start else &self.reasoning_start;
        const buffer = if (kind == .text) self.result.text.items else self.result.reasoning_text.items;
        if (buffer.len == start.*) return;
        const owned = self.result.arena.allocator();
        const text = try owned.dupe(u8, buffer[start.*..]);
        try self.content.append(owned, @unionInit(ContentPart, @tagName(kind), .{ .text = text }));
        start.* = buffer.len;
    }

    fn onPart(ctx: ?*anyopaque, part: provider_types.LanguageModelV3StreamPart) void {
        const self: *StepBridge = @ptrCast(@alignCast(ctx.?));
        if (self.stopped()) return;
        const owned = self.result.arena.allocator();
        if (part != .text_delta) self.flush(.text) catch |err| return self.fail(err);
        if (part != .reasoning_delta) self.flush(.reasoning) catch |err| return self.fail(err);
        switch (part) {
            .stream_start => |start| self.warnings = model_call.describeWarnings(owned, start.warnings) catch |err| return self.fail(err),
            .text_delta => |d| self.emit(.{ .text_delta = .{ .text = d.delta } }),
            .reasoning_delta => |d| self.emit(.{ .reasoning_delta = .{ .text = d.delta } }),
            .tool_input_start => |start| self.emit(.{ .tool_call_start = .{
                .tool_call_id = start.id,
                .tool_name = start.tool_name,
            } }),
            .tool_input_delta => |d| self.emit(.{ .tool_call_delta = .{
                .tool_call_id = d.id,
                .args_delta = d.delta,
            } }),
            .tool_call => |call| {
                const copy = model_call.copyToolCall(owned, call) catch |err| return self.fail(err);
                self.content.append(owned, .{ .tool_call = copy }) catch |err| return self.fail(err);
                self.emit(.{ .tool_call_complete = copy });
            },
            .tool_result => |result| {
                // A final result follows a preliminary one
                if (result.preliminary) return;
                const copy = model_call.copyToolResult(owned, result) catch |err| return self.fail(err);
                self.content.append(owned, .{ .tool_result = copy }) catch |err| return self.fail(err);
                self.emit(.{ .tool_result = copy });
            },
            .file => |file| {
                const copy = model_call.copyContent(owned, &.{.{ .file = file }}) catch |err| return self.fail(err);
                self.content.appendSlice(owned, copy) catch |err| return self.fail(err);
            },
            .response_metadata => |metadata| self.setResponse(metadata) catch |err| self.fail(err),
            // Held back until the tools of this step have run
            .finish => |finish| self.finish = finish,
            .@"error" => |e| {
                // A provider may still send finish after an error event.
                self.emit(.{ .@"error" = .{ .message = e.message orelse "Unknown error" } });
                if (self.state == .active) self.state = .error_part;
            },
            else => {},
        }
    }

    fn setResponse(self: *StepBridge, metadata: @FieldType(provider_types.LanguageModelV3StreamPart, "response_metadata")) !void {
        const owned = self.result.arena.allocator();
        const response = ResponseMetadata{
            .id = try owned.dupe(u8, metadata.id orelse ""),
            .model_id = try owned.dupe(u8, metadata.model_id orelse self.result.options.model.getModelId()),
            .timestamp = metadata.timestamp orelse provider_types.wallSeconds(),
        };
        self.response = response;
        self.result.response = response;
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *StepBridge = @ptrCast(@alignCast(ctx.?));
        if (!self.stopped()) self.fail(err);
    }

    fn onComplete(ctx: ?*anyopaque, _: ?LanguageModelV3.StreamCompleteInfo) void {
        const self: *StepBridge = @ptrCast(@alignCast(ctx.?));
        self.completed = true;
    }

    fn complete(self: *StepBridge) void {
        // A provider error part still ends the event stream. A failed callback does not.
        if (self.completed and self.state != .failed) self.callbacks.on_complete(self.callbacks.context);
    }
};

/// Stream text generation using a language model.
/// All callbacks run before this returns. Once streaming has started, failures are
/// reported through `on_error`. Free the result with `deinit` and `allocator.destroy`.
pub fn streamText(
    allocator: std.mem.Allocator,
    options: StreamTextOptions,
) StreamTextError!*StreamTextResult {
    if (options.max_steps == 0) return error.MaxStepsExceeded;

    // Request-scoped data
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var messages = try model_call.initialMessages(arena_allocator, options.system, options.prompt, options.messages);

    // Check request context for cancellation/timeout
    if (options.request_context) |ctx| {
        if (ctx.isDone()) return StreamTextError.Cancelled;
    }

    // Create result handle
    const result = allocator.create(StreamTextResult) catch return StreamTextError.OutOfMemory;
    result.* = StreamTextResult.init(allocator, options);
    errdefer {
        result.deinit();
        allocator.destroy(result);
    }

    while (true) {
        const call_options = try model_call.buildCallOptions(arena_allocator, messages.items, .{
            .settings = options.settings,
            .tools = options.tools,
            .tool_choice = options.tool_choice,
            .error_diagnostic = options.error_diagnostic,
        });

        // Safety: bridge is stack-allocated but this is safe because doStream
        // completes all callbacks synchronously before returning. See the
        // doStream contract in LanguageModelV3.VTable.
        var bridge = StepBridge{
            .result = result,
            .callbacks = options.callbacks,
            .text_start = result.text.items.len,
            .reasoning_start = result.reasoning_text.items.len,
        };
        const calls_start = result.tool_calls.items.len;
        const results_start = result.tool_results.items.len;
        options.model.doStream(call_options, arena_allocator, .{
            .on_part = StepBridge.onPart,
            .on_error = StepBridge.onError,
            .on_complete = StepBridge.onComplete,
            .ctx = &bridge,
        });
        if (bridge.stopped()) {
            bridge.complete();
            return result;
        }
        const finish = bridge.finish orelse {
            bridge.complete();
            return result;
        };

        const owned = result.arena.allocator();
        // Only provider parts went through onPart. Local results belong to the tool message.
        const round = model_call.executeTools(owned, options.tools, options.context, options.request_context, result.tool_calls.items[calls_start..]) catch |err| {
            bridge.fail(err);
            return result;
        };
        for (round.results) |tool_result| bridge.emit(.{ .tool_result = tool_result });
        if (bridge.stopped()) return result;

        const content = bridge.content.items;
        const reasoning = try model_call.joinText(owned, content, .reasoning);
        const usage = model_call.mapUsage(finish.usage);
        const finish_reason = model_call.mapFinishReason(finish.finish_reason);
        const step_type: StepType = if (result.steps.items.len == 0) .initial else .tool_result;
        try result.steps.append(allocator, .{
            .content = content,
            .text = try model_call.joinText(owned, content, .text),
            .reasoning_text = if (reasoning.len == 0) null else reasoning,
            .warnings = bridge.warnings,
            .finish_reason = finish_reason,
            .usage = usage,
            .tool_calls = try owned.dupe(ToolCall, result.tool_calls.items[calls_start..]),
            .tool_results = try owned.dupe(ToolResult, result.tool_results.items[results_start..]),
            .response = bridge.response orelse .{ .id = "", .model_id = options.model.getModelId(), .timestamp = 0 },
        });

        if (!round.can_continue or result.steps.items.len >= options.max_steps) {
            bridge.emit(.{ .finish = .{
                .finish_reason = finish_reason,
                .usage = usage,
                .total_usage = result.total_usage.add(usage),
            } });
            bridge.complete();
            return result;
        }
        bridge.emit(.{ .step_finish = .{ .finish_reason = finish_reason, .usage = usage, .step_type = step_type } });
        if (bridge.stopped()) return result;
        try model_call.appendToolRound(arena_allocator, &messages, content, round.results);
    }
}

/// Borrow the final step like generateText. Incomplete streams retain partial output.
/// The returned slices are valid until the stream result is deinitialized.
pub fn toGenerateTextResult(stream_result: *StreamTextResult) generate_text.GenerateTextResult {
    const steps = stream_result.steps.items;
    const final: ?StepResult = if (stream_result.is_complete and steps.len != 0) steps[steps.len - 1] else null;
    return .{
        .text = if (final) |step| step.text else stream_result.getText(),
        .reasoning_text = if (final) |step| step.reasoning_text else stream_result.getReasoningText(),
        .content = if (final) |step| step.content else &.{},
        .tool_calls = if (final) |step| step.tool_calls else stream_result.tool_calls.items,
        .tool_results = if (final) |step| step.tool_results else stream_result.tool_results.items,
        .finish_reason = stream_result.finish_reason orelse .other,
        .usage = stream_result.usage,
        .total_usage = stream_result.total_usage,
        .response = if (final) |step| step.response else stream_result.response orelse .{
            .id = "",
            .model_id = "",
            .timestamp = 0,
        },
        .steps = steps,
        .warnings = if (final) |step| step.warnings else null,
    };
}

test "StreamTextResult init and deinit" {
    const allocator = std.testing.allocator;
    const callbacks = StreamCallbacks{
        .on_part = struct {
            fn f(_: StreamPart, _: ?*anyopaque) void {}
        }.f,
        .on_error = struct {
            fn f(_: anyerror, _: ?*anyopaque) void {}
        }.f,
        .on_complete = struct {
            fn f(_: ?*anyopaque) void {}
        }.f,
    };

    const model: LanguageModelV3 = undefined;
    var result = StreamTextResult.init(allocator, .{
        .model = @constCast(&model),
        .prompt = "Hello",
        .callbacks = callbacks,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 0), result.text.items.len);
}

test "streamText delivers chunks from mock provider" {
    const allocator = std.testing.allocator;

    const MockModel = struct {
        const Self = @This();

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-model";
        }

        pub fn getSupportedUrls(
            _: *const Self,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.SupportedUrlsResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.Unsupported });
        }

        pub fn doGenerate(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.NotImplemented });
        }

        pub fn doStream(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callbacks: LanguageModelV3.StreamCallbacks,
        ) void {
            callbacks.on_part(callbacks.ctx, .{ .stream_start = .{
                .warnings = &.{provider_types.SharedV3Warning.otherWarning("sample warning")},
            } });
            callbacks.on_part(callbacks.ctx, .{ .response_metadata = .{ .id = "response-id" } });
            callbacks.on_part(callbacks.ctx, provider_types.language_model.textDelta("t1", "Hel"));
            callbacks.on_part(callbacks.ctx, provider_types.language_model.textDelta("t1", "lo"));
            callbacks.on_part(callbacks.ctx, .{ .reasoning_delta = .{ .id = "r1", .delta = "thinking" } });
            var bytes = "data".*;
            callbacks.on_part(callbacks.ctx, .{ .file = .{
                .media_type = "application/octet-stream",
                .data = .{ .binary = &bytes },
            } });
            @memset(&bytes, 0);
            callbacks.on_part(callbacks.ctx, provider_types.language_model.textDelta("t2", " World"));
            // Emit finish
            callbacks.on_part(callbacks.ctx, provider_types.language_model.finish(
                provider_types.LanguageModelV3Usage.initWithTotals(5, 10),
                .stop,
            ));
            callbacks.on_complete(callbacks.ctx, null);
        }
    };

    var mock = MockModel{};
    var model = provider_types.asLanguageModel(MockModel, &mock);

    // Track received text via ai-level callbacks
    const TestCtx = struct {
        alloc: std.mem.Allocator,
        text_buf: std.ArrayList(u8),

        fn onPart(part: StreamPart, ctx_raw: ?*anyopaque) void {
            if (ctx_raw) |p| {
                const self: *@This() = @ptrCast(@alignCast(p));
                switch (part) {
                    .text_delta => |d| {
                        self.text_buf.appendSlice(self.alloc, d.text) catch @panic("OOM in test");
                    },
                    else => {},
                }
            }
        }

        fn onError(_: anyerror, _: ?*anyopaque) void {}
        fn onComplete(_: ?*anyopaque) void {}
    };

    var test_ctx = TestCtx{ .alloc = allocator, .text_buf = std.ArrayList(u8).empty };
    defer test_ctx.text_buf.deinit(allocator);

    const ctx_ptr: *anyopaque = @ptrCast(&test_ctx);
    const result = try streamText(allocator, .{
        .model = &model,
        .prompt = "Say hello",
        .callbacks = .{
            .on_part = TestCtx.onPart,
            .on_error = TestCtx.onError,
            .on_complete = TestCtx.onComplete,
            .context = ctx_ptr,
        },
    });
    defer {
        result.deinit();
        allocator.destroy(result);
    }

    // The streaming should have delivered "Hello World" via the model's doStream
    try std.testing.expectEqualStrings("Hello World", result.getText());
    try std.testing.expectEqualStrings("Hello World", test_ctx.text_buf.items);
    const converted = toGenerateTextResult(result);
    try std.testing.expectEqual(4, converted.content.len);
    try std.testing.expectEqualStrings("Hello", converted.content[0].text.text);
    try std.testing.expectEqualStrings("thinking", converted.content[1].reasoning.text);
    try std.testing.expectEqualStrings("application/octet-stream", converted.content[2].file.mime_type);
    try std.testing.expectEqualStrings("data", converted.content[2].file.data);
    try std.testing.expectEqualStrings(" World", converted.content[3].text.text);
    try std.testing.expectEqualStrings("Hello World", converted.text);
    try std.testing.expectEqualStrings("thinking", converted.reasoning_text.?);
    try std.testing.expectEqualStrings("response-id", converted.response.id);
    try std.testing.expectEqualStrings("Warning: sample warning", converted.warnings.?[0]);
    try std.testing.expectEqualStrings("Warning: sample warning", converted.steps[0].warnings.?[0]);
}

test "toGenerateTextResult uses the final step only after completion" {
    var result = StreamTextResult.init(std.testing.allocator, undefined);
    defer result.deinit();
    const first = StepResult{
        .text = "first",
        .content = &.{.{ .text = .{ .text = "first" } }},
        .tool_calls = &.{},
        .tool_results = &.{},
        .finish_reason = .tool_calls,
        .usage = .{},
        .response = .{ .id = "id", .model_id = "mock", .timestamp = 0 },
        .warnings = &.{"first warning"},
    };
    try result.steps.append(result.allocator, first);
    try result.processPart(.{ .text_delta = .{ .text = "firstlast" } });
    const partial = toGenerateTextResult(&result);
    try std.testing.expect(!partial.isComplete());
    try std.testing.expectEqualStrings("firstlast", partial.text);
    var last = first;
    last.text = "last";
    last.content = &.{.{ .text = .{ .text = "last" } }};
    last.finish_reason = .stop;
    last.warnings = null;
    try result.steps.append(result.allocator, last);
    try result.processPart(.{ .finish = .{ .finish_reason = .stop, .usage = .{}, .total_usage = .{} } });
    const complete = toGenerateTextResult(&result);
    try std.testing.expectEqualStrings("last", complete.text);
    try std.testing.expectEqualStrings("last", complete.content[0].text.text);
    try std.testing.expect(complete.warnings == null);
    try std.testing.expectEqualStrings("first warning", complete.steps[0].warnings.?[0]);
}

test "StreamTextResult process text delta" {
    const allocator = std.testing.allocator;
    const callbacks = StreamCallbacks{
        .on_part = struct {
            fn f(_: StreamPart, _: ?*anyopaque) void {}
        }.f,
        .on_error = struct {
            fn f(_: anyerror, _: ?*anyopaque) void {}
        }.f,
        .on_complete = struct {
            fn f(_: ?*anyopaque) void {}
        }.f,
    };

    const model: LanguageModelV3 = undefined;
    var result = StreamTextResult.init(allocator, .{
        .model = @constCast(&model),
        .prompt = "Hello",
        .callbacks = callbacks,
    });
    defer result.deinit();

    try result.processPart(.{ .text_delta = .{ .text = "Hello" } });
    try result.processPart(.{ .text_delta = .{ .text = " World" } });

    try std.testing.expectEqualStrings("Hello World", result.getText());
}

test "streamText calls error callback on model failure" {
    const MockFailStreamModel = struct {
        const Self = @This();

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-fail-stream";
        }

        pub fn getSupportedUrls(
            _: *const Self,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.SupportedUrlsResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.Unsupported });
        }

        pub fn doGenerate(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.ModelError });
        }

        pub fn doStream(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callbacks: LanguageModelV3.StreamCallbacks,
        ) void {
            // Simulate error during streaming
            callbacks.on_error(callbacks.ctx, error.HttpRequestFailed);
        }
    };

    const TestCtx = struct {
        error_received: bool = false,
        complete_received: bool = false,

        fn onPart(_: StreamPart, _: ?*anyopaque) void {}
        fn onError(_: anyerror, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.error_received = true;
        }
        fn onComplete(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.complete_received = true;
        }
    };

    var test_ctx = TestCtx{};

    var mock = MockFailStreamModel{};
    var model = provider_types.asLanguageModel(MockFailStreamModel, &mock);

    const result = try streamText(std.testing.allocator, .{
        .model = &model,
        .prompt = "This should fail during streaming",
        .callbacks = .{
            .on_part = TestCtx.onPart,
            .on_error = TestCtx.onError,
            .on_complete = TestCtx.onComplete,
            .context = @ptrCast(&test_ctx),
        },
    });
    defer {
        result.deinit();
        std.testing.allocator.destroy(result);
    }

    try std.testing.expect(test_ctx.error_received);
}

test "streamText with empty prompt returns error" {
    const MockModel3 = struct {
        const Self = @This();

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getSupportedUrls(
            _: *const Self,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.SupportedUrlsResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.Unsupported });
        }

        pub fn doGenerate(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.ModelError });
        }

        pub fn doStream(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callbacks: LanguageModelV3.StreamCallbacks,
        ) void {
            callbacks.on_complete(callbacks.ctx, null);
        }
    };

    var mock = MockModel3{};
    var model = provider_types.asLanguageModel(MockModel3, &mock);

    const callbacks = StreamCallbacks{
        .on_part = struct {
            fn f(_: StreamPart, _: ?*anyopaque) void {}
        }.f,
        .on_error = struct {
            fn f(_: anyerror, _: ?*anyopaque) void {}
        }.f,
        .on_complete = struct {
            fn f(_: ?*anyopaque) void {}
        }.f,
    };

    // Neither prompt nor messages provided
    const result = streamText(std.testing.allocator, .{
        .model = &model,
        .callbacks = callbacks,
    });

    try std.testing.expectError(StreamTextError.InvalidPrompt, result);
}

test "streamText many chunks don't leak memory" {
    const MockManyChunksModel = struct {
        const Self = @This();

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-chunks";
        }

        pub fn getSupportedUrls(
            _: *const Self,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.SupportedUrlsResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.Unsupported });
        }

        pub fn doGenerate(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.ModelError });
        }

        pub fn doStream(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callbacks: LanguageModelV3.StreamCallbacks,
        ) void {
            // Emit 100 text delta chunks
            callbacks.on_part(callbacks.ctx, .{ .text_start = .{ .id = "text-0" } });
            var i: u32 = 0;
            while (i < 100) : (i += 1) {
                callbacks.on_part(callbacks.ctx, .{ .text_delta = .{ .id = "text-0", .delta = "chunk " } });
            }
            callbacks.on_part(callbacks.ctx, .{ .text_end = .{ .id = "text-0" } });
            callbacks.on_part(callbacks.ctx, .{
                .finish = .{
                    .finish_reason = .stop,
                    .usage = provider_types.LanguageModelV3Usage.initWithTotals(10, 100),
                },
            });
            callbacks.on_complete(callbacks.ctx, null);
        }
    };

    const TestCtx = struct {
        chunk_count: u32 = 0,
        completed: bool = false,

        fn onPart(_: StreamPart, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.chunk_count += 1;
        }

        fn onError(_: anyerror, _: ?*anyopaque) void {}

        fn onComplete(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.completed = true;
        }
    };

    var test_ctx = TestCtx{};

    var mock = MockManyChunksModel{};
    var model = provider_types.asLanguageModel(MockManyChunksModel, &mock);

    const result = try streamText(std.testing.allocator, .{
        .model = &model,
        .prompt = "Generate a long response",
        .callbacks = .{
            .on_part = TestCtx.onPart,
            .on_error = TestCtx.onError,
            .on_complete = TestCtx.onComplete,
            .context = @ptrCast(&test_ctx),
        },
    });
    defer {
        result.deinit();
        std.testing.allocator.destroy(result);
    }

    try std.testing.expect(test_ctx.completed);
    // translatePart skips text_start and text_end (returns null)
    // Only 100 text_deltas + 1 finish = 101 parts reach the callback
    try std.testing.expectEqual(@as(u32, 101), test_ctx.chunk_count);
}
