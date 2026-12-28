const std = @import("std");
const provider_types = @import("provider");
const model_call = @import("model-call.zig");
const LanguageModelV3 = provider_types.LanguageModelV3;

/// Finish reasons for text generation
pub const FinishReason = enum {
    stop,
    length,
    tool_calls,
    content_filter,
    other,
    unknown,
};

/// Token usage information
pub const LanguageModelUsage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    total_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    cached_input_tokens: ?u64 = null,

    /// Use an explicit total when present, otherwise sum the reported counts.
    pub fn knownTotal(self: LanguageModelUsage) ?u64 {
        return self.total_tokens orelse addOptional(self.input_tokens, self.output_tokens);
    }

    pub fn add(self: LanguageModelUsage, other: LanguageModelUsage) LanguageModelUsage {
        return .{
            .input_tokens = addOptional(self.input_tokens, other.input_tokens),
            .output_tokens = addOptional(self.output_tokens, other.output_tokens),
            .total_tokens = addOptional(self.knownTotal(), other.knownTotal()),
            .reasoning_tokens = addOptional(self.reasoning_tokens, other.reasoning_tokens),
            .cached_input_tokens = addOptional(self.cached_input_tokens, other.cached_input_tokens),
        };
    }

    fn addOptional(a: ?u64, b: ?u64) ?u64 {
        if (a == null and b == null) return null;
        return (a orelse 0) +| (b orelse 0);
    }
};

/// Tool call representation
pub const ToolCall = struct {
    tool_call_id: []const u8,
    tool_name: []const u8,
    /// Parsed arguments, or the raw text as a string if the model sent invalid JSON
    input: std.json.Value,
    /// The provider runs this call itself
    provider_executed: bool = false,
};

/// Tool result representation
pub const ToolResult = struct {
    tool_call_id: []const u8,
    tool_name: []const u8,
    output: std.json.Value,
};

/// Content part types
pub const ContentPart = union(enum) {
    text: TextPart,
    tool_call: ToolCall,
    tool_result: ToolResult,
    reasoning: ReasoningPart,
    file: FilePart,
};

pub const TextPart = struct {
    text: []const u8,
};

pub const ReasoningPart = struct {
    text: []const u8,
    signature: ?[]const u8 = null,
};

pub const FilePart = struct {
    /// Raw bytes of the file, or its http(s) URL
    data: []const u8,
    mime_type: []const u8,
};

/// Response metadata
pub const ResponseMetadata = struct {
    id: []const u8,
    model_id: []const u8,
    timestamp: i64,
    headers: ?std.StringHashMap([]const u8) = null,
};

/// Step result for multi-step generation
pub const StepResult = struct {
    content: []const ContentPart,
    text: []const u8,
    reasoning_text: ?[]const u8 = null,
    finish_reason: FinishReason,
    usage: LanguageModelUsage,
    tool_calls: []const ToolCall,
    tool_results: []const ToolResult,
    response: ResponseMetadata,
    warnings: ?[]const []const u8 = null,
};

/// Result of generateText
pub const GenerateTextResult = struct {
    /// The generated text from the last step
    text: []const u8,

    /// Reasoning text if available
    reasoning_text: ?[]const u8 = null,

    /// Content parts from the last step
    content: []const ContentPart,

    /// Tool calls made in the last step
    tool_calls: []const ToolCall,

    /// Tool results from the last step
    tool_results: []const ToolResult,

    /// Reason generation finished
    finish_reason: FinishReason,

    /// Token usage for the last step
    usage: LanguageModelUsage,

    /// Total usage across all steps
    total_usage: LanguageModelUsage,

    /// Response metadata
    response: ResponseMetadata,

    /// All steps in multi-step generation
    steps: []const StepResult,

    /// Warnings from the model
    warnings: ?[]const []const u8 = null,

    /// Internal: owns everything the result refers to
    _arena: ?std.heap.ArenaAllocator = null,

    /// Get the generated text, returning error if no content was generated
    pub fn getText(self: *const GenerateTextResult) ![]const u8 {
        if (self.text.len == 0 and self.finish_reason == .other) {
            return error.NoContentGenerated;
        }
        return self.text;
    }

    /// Check if generation completed normally (stop or tool_calls)
    pub fn isComplete(self: *const GenerateTextResult) bool {
        return self.finish_reason == .stop or self.finish_reason == .tool_calls;
    }

    /// Get the input and output token count across all steps.
    pub fn totalTokens(self: *const GenerateTextResult) u64 {
        return self.total_usage.knownTotal() orelse 0;
    }

    /// Check if there are any tool calls
    pub fn hasToolCalls(self: *const GenerateTextResult) bool {
        return self.tool_calls.len > 0;
    }

    /// Clean up resources allocated by generateText.
    /// Must be called when the result is no longer needed.
    pub fn deinit(self: *GenerateTextResult, allocator: std.mem.Allocator) void {
        _ = allocator;
        if (self._arena) |arena| arena.deinit();
        self._arena = null;
    }
};

/// Call settings for text generation
pub const CallSettings = struct {
    max_output_tokens: ?u32 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?u32 = null,
    presence_penalty: ?f64 = null,
    frequency_penalty: ?f64 = null,
    stop_sequences: ?[]const []const u8 = null,
    seed: ?u64 = null,
};

/// Message roles
pub const MessageRole = enum {
    system,
    user,
    assistant,
    tool,
};

/// Message content types
pub const MessageContent = union(enum) {
    text: []const u8,
    parts: []const ContentPart,
};

/// A single message in the conversation
pub const Message = struct {
    role: MessageRole,
    content: MessageContent,
};

/// Tool definition
pub const ToolDefinition = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    parameters: std.json.Value,
    /// Called with the arguments when the model uses the tool. The output is copied.
    /// Without it, the call is returned to the caller in `tool_calls`.
    execute: ?*const fn (input: std.json.Value, context: ?*anyopaque) anyerror!std.json.Value = null,
};

/// Tool choice options
pub const ToolChoice = union(enum) {
    auto,
    none,
    required,
    tool: []const u8,
};

/// Options for generateText
pub const GenerateTextOptions = struct {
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

    /// Maximum retries on failure
    max_retries: u32 = 0,

    /// Context passed to tool execution
    context: ?*anyopaque = null,

    /// Callback when each step finishes
    on_step_finish: ?*const fn (step: StepResult, context: ?*anyopaque) void = null,

    /// Callback context
    callback_context: ?*anyopaque = null,

    /// Request context for timeout/cancellation
    request_context: ?*const @import("../context.zig").RequestContext = null,

    /// Explicit retry policy. When present, its budget replaces max_retries.
    retry_policy: ?@import("../retry.zig").RetryPolicy = null,

    /// Error diagnostic out-parameter for rich error context on failure.
    error_diagnostic: ?*provider_types.ErrorDiagnostic = null,
};

/// Error types for text generation
pub const GenerateTextError = error{
    ModelError,
    NetworkError,
    InvalidPrompt,
    ToolExecutionError,
    MaxStepsExceeded,
    Cancelled,
    OutOfMemory,
};

fn waitForRetry(policy: @import("../retry.zig").RetryPolicy, attempt: u32, context: ?*const @import("../context.zig").RequestContext) error{Cancelled}!void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var seed: u64 = 0;
    if (policy.jitter) io.random(std.mem.asBytes(&seed));
    var prng = std.Random.DefaultPrng.init(seed);
    var random = prng.random();
    var remaining = policy.delayMs(attempt, &random);
    while (true) {
        if (context) |ctx| if (ctx.isDone()) return error.Cancelled;
        if (remaining == 0) return;
        const delay = @min(remaining, if (context == null) @as(u64, 60_000) else 25);
        std.Io.sleep(io, .fromMilliseconds(@intCast(delay)), .awake) catch return error.Cancelled;
        remaining -= delay;
    }
}

/// Generate text using a language model
pub fn generateText(
    allocator: std.mem.Allocator,
    options: GenerateTextOptions,
) GenerateTextError!GenerateTextResult {
    if (options.max_steps == 0) return error.MaxStepsExceeded;

    // Request-scoped data
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Data the result refers to
    var result_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer result_arena.deinit();
    const owned = result_arena.allocator();

    var messages = try model_call.initialMessages(arena_allocator, options.system, options.prompt, options.messages);
    var steps = std.ArrayList(StepResult).empty;
    var total_usage = LanguageModelUsage{};

    // Multi-step loop
    var step_count: u32 = 0;
    while (step_count < options.max_steps) : (step_count += 1) {
        // Check request context for cancellation/timeout
        if (options.request_context) |ctx| {
            if (ctx.isDone()) return GenerateTextError.Cancelled;
        }

        const policy = options.retry_policy orelse @import("../retry.zig").RetryPolicy{ .max_retries = options.max_retries };
        var local_diagnostic: provider_types.ErrorDiagnostic = .{};
        const diagnostic = options.error_diagnostic orelse &local_diagnostic;
        const call_options = try model_call.buildCallOptions(arena_allocator, messages.items, .{
            .settings = options.settings,
            .tools = options.tools,
            .tool_choice = options.tool_choice,
            .error_diagnostic = if (policy.max_retries > 0) diagnostic else options.error_diagnostic,
        });

        // Retrying a model request must never repeat a completed tool or spend a step.
        var attempt: u32 = 0;
        var attempt_arena = std.heap.ArenaAllocator.init(allocator);
        defer attempt_arena.deinit();
        const generated = while (true) {
            diagnostic.* = .{};
            const response = model_call.generate(options.model, call_options, attempt_arena.allocator()) catch |err| {
                if (options.request_context) |ctx| if (ctx.isDone()) return error.Cancelled;
                const status = if (diagnostic.kind == .timeout) @as(?u16, 408) else diagnostic.status_code;
                if (!policy.shouldRetry(attempt, status)) return err;
                _ = attempt_arena.reset(.free_all);
                try waitForRetry(policy, attempt, options.request_context);
                attempt += 1;
                continue;
            };
            break response;
        };

        const content = try model_call.copyContent(owned, generated.content);
        const tool_calls = try model_call.selectParts(ToolCall, owned, content, "tool_call");
        const provider_results = try model_call.selectParts(ToolResult, owned, content, "tool_result");
        const round = try model_call.executeTools(owned, options.tools, options.context, options.request_context, tool_calls);
        const reasoning = try model_call.joinText(owned, content, .reasoning);
        const metadata: @FieldType(LanguageModelV3.ResponseInfo, "metadata") = if (generated.response) |r| r.metadata else .{};

        const step_result = StepResult{
            .content = content,
            .text = try model_call.joinText(owned, content, .text),
            .reasoning_text = if (reasoning.len > 0) reasoning else null,
            .finish_reason = model_call.mapFinishReason(generated.finish_reason),
            .usage = model_call.mapUsage(generated.usage),
            .tool_calls = tool_calls,
            .tool_results = try std.mem.concat(owned, ToolResult, &.{ provider_results, round.results }),
            .response = .{
                .id = try owned.dupe(u8, metadata.id orelse ""),
                .model_id = try owned.dupe(u8, metadata.model_id orelse options.model.getModelId()),
                .timestamp = provider_types.wallSeconds(),
            },
            .warnings = try model_call.describeWarnings(owned, generated.warnings),
        };

        total_usage = total_usage.add(step_result.usage);
        try steps.append(owned, step_result);

        // Call step callback if provided
        if (options.on_step_finish) |callback| {
            callback(step_result, options.callback_context);
        }

        if (!round.can_continue) break;
        try model_call.appendToolRound(arena_allocator, &messages, content, round.results);
    }

    const final_step = steps.items[steps.items.len - 1];

    return GenerateTextResult{
        .text = final_step.text,
        .reasoning_text = final_step.reasoning_text,
        .content = final_step.content,
        .tool_calls = final_step.tool_calls,
        .tool_results = final_step.tool_results,
        .finish_reason = final_step.finish_reason,
        .usage = final_step.usage,
        .total_usage = total_usage,
        .response = final_step.response,
        .steps = steps.items,
        .warnings = final_step.warnings,
        ._arena = result_arena,
    };
}

test "GenerateTextOptions default values" {
    const model: LanguageModelV3 = undefined;
    const options = GenerateTextOptions{
        .model = @constCast(&model),
        .prompt = "Hello",
    };
    try std.testing.expect(options.max_steps == 1);
    try std.testing.expect(options.max_retries == 0);
}

test "generateText returns text from mock provider" {
    const MockModel = struct {
        const Self = @This();

        const mock_content = [_]provider_types.LanguageModelV3Content{
            .{ .text = .{ .text = "Hello from mock model!" } },
        };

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
            callback(ctx, .{ .success = .{
                .content = &mock_content,
                .finish_reason = .stop,
                .usage = provider_types.LanguageModelV3Usage.initWithTotals(10, 20),
            } });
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

    var mock = MockModel{};
    var model = provider_types.asLanguageModel(MockModel, &mock);

    var result = try generateText(std.testing.allocator, .{
        .model = &model,
        .prompt = "Say hello",
    });
    defer result.deinit(std.testing.allocator);

    // This should return the text from the mock model's doGenerate response
    try std.testing.expectEqualStrings("Hello from mock model!", result.text);
}

test "LanguageModelUsage add" {
    const usage1 = LanguageModelUsage{
        .input_tokens = 100,
        .output_tokens = 50,
    };
    const usage2 = LanguageModelUsage{
        .input_tokens = 200,
        .output_tokens = 100,
    };
    const total = usage1.add(usage2);
    try std.testing.expectEqual(@as(?u64, 300), total.input_tokens);
    try std.testing.expectEqual(@as(?u64, 150), total.output_tokens);
    try std.testing.expectEqual(450, total.total_tokens.?);

    const explicit = LanguageModelUsage{ .total_tokens = 10 };
    try std.testing.expectEqual(160, explicit.add(usage1).total_tokens.?);
}

test "LanguageModelUsage add saturates and preserves missing counts" {
    const max = std.math.maxInt(u64);
    const usage = LanguageModelUsage{ .input_tokens = max, .cached_input_tokens = max };
    const total = usage.add(.{ .input_tokens = 1, .cached_input_tokens = 1 });
    try std.testing.expectEqual(max, total.input_tokens.?);
    try std.testing.expectEqual(max, total.cached_input_tokens.?);
    try std.testing.expectEqual(max, total.total_tokens.?);
    try std.testing.expectEqual(null, total.output_tokens);
}

test "generateText multi-turn conversation" {
    const MockMultiTurnModel = struct {
        const Self = @This();

        const response_content = [_]provider_types.LanguageModelV3Content{
            .{ .text = .{ .text = "Paris is the capital of France." } },
        };

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-multiturn";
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
            call_options: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            // Verify multi-turn prompt structure:
            // system + user + assistant + user = 4 messages
            if (call_options.prompt.len < 4) {
                callback(ctx, .{ .failure = error.InvalidPrompt });
                return;
            }
            // Verify roles: system, user, assistant, user
            if (call_options.prompt[0].role != .system or
                call_options.prompt[1].role != .user or
                call_options.prompt[2].role != .assistant or
                call_options.prompt[3].role != .user)
            {
                callback(ctx, .{ .failure = error.InvalidPrompt });
                return;
            }
            callback(ctx, .{ .success = .{
                .content = &response_content,
                .finish_reason = .stop,
                .usage = provider_types.LanguageModelV3Usage.initWithTotals(25, 10),
            } });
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

    var mock = MockMultiTurnModel{};
    var model = provider_types.asLanguageModel(MockMultiTurnModel, &mock);

    var result = try generateText(std.testing.allocator, .{
        .model = &model,
        .system = "You are a geography expert.",
        .messages = &[_]Message{
            .{ .role = .user, .content = .{ .text = "What is the capital of France?" } },
            .{ .role = .assistant, .content = .{ .text = "The capital of France is Paris." } },
            .{ .role = .user, .content = .{ .text = "Tell me more about it." } },
        },
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Paris is the capital of France.", result.text);
    try std.testing.expectEqual(@as(?u64, 25), result.usage.input_tokens);
}

test "generateText returns error on model failure" {
    const MockFailModel = struct {
        const Self = @This();

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-fail";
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

    var mock = MockFailModel{};
    var model = provider_types.asLanguageModel(MockFailModel, &mock);

    const result = generateText(std.testing.allocator, .{
        .model = &model,
        .prompt = "This should fail",
    });

    try std.testing.expectError(GenerateTextError.ModelError, result);
}

test "generateText returns error on empty prompt" {
    const MockModel2 = struct {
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
            callback(ctx, .{ .success = .{
                .content = &[_]provider_types.LanguageModelV3Content{},
                .finish_reason = .stop,
                .usage = provider_types.LanguageModelV3Usage.init(),
            } });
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

    var mock = MockModel2{};
    var model = provider_types.asLanguageModel(MockModel2, &mock);

    // Neither prompt nor messages provided
    const result = generateText(std.testing.allocator, .{
        .model = &model,
    });

    try std.testing.expectError(GenerateTextError.InvalidPrompt, result);
}

test "generateText sequential requests don't leak memory" {
    const MockStressModel = struct {
        const Self = @This();

        const mock_content = [_]provider_types.LanguageModelV3Content{
            .{ .text = .{ .text = "Response" } },
        };

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-stress";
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
            callback(ctx, .{ .success = .{
                .content = &mock_content,
                .finish_reason = .stop,
                .usage = provider_types.LanguageModelV3Usage.initWithTotals(5, 10),
            } });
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

    var mock = MockStressModel{};
    var model = provider_types.asLanguageModel(MockStressModel, &mock);

    // Run 50 sequential requests - testing allocator detects leaks
    var i: u32 = 0;
    while (i < 50) : (i += 1) {
        var result = try generateText(std.testing.allocator, .{
            .model = &model,
            .prompt = "Hello",
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("Response", result.text);
    }
}

test "generateText steps remain valid after return (no use-after-free)" {
    const MockModel3 = struct {
        const Self = @This();

        const mock_content = [_]provider_types.LanguageModelV3Content{
            .{ .text = .{ .text = "Step result text" } },
        };

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-steps";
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
            callback(ctx, .{ .success = .{
                .content = &mock_content,
                .finish_reason = .stop,
                .usage = provider_types.LanguageModelV3Usage.initWithTotals(10, 20),
            } });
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

    var result = try generateText(std.testing.allocator, .{
        .model = &model,
        .prompt = "Test steps",
    });
    defer result.deinit(std.testing.allocator);

    // Verify steps data is accessible and valid after function return
    try std.testing.expectEqual(@as(usize, 1), result.steps.len);
    try std.testing.expectEqualStrings("Step result text", result.steps[0].text);
    try std.testing.expectEqual(FinishReason.stop, result.steps[0].finish_reason);
    try std.testing.expectEqual(@as(?u64, 10), result.steps[0].usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 20), result.steps[0].usage.output_tokens);
}

test "GenerateTextResult.getText returns text" {
    const result = GenerateTextResult{
        .text = "Hello world",
        .content = &.{},
        .tool_calls = &.{},
        .tool_results = &.{},
        .finish_reason = .stop,
        .usage = .{ .input_tokens = 10, .output_tokens = 5 },
        .total_usage = .{ .input_tokens = 10, .output_tokens = 5 },
        .response = .{ .id = "1", .model_id = "test", .timestamp = 0 },
        .steps = &.{},
    };
    try std.testing.expectEqualStrings("Hello world", try result.getText());
}

test "GenerateTextResult.isComplete" {
    const complete = GenerateTextResult{
        .text = "done",
        .content = &.{},
        .tool_calls = &.{},
        .tool_results = &.{},
        .finish_reason = .stop,
        .usage = .{},
        .total_usage = .{},
        .response = .{ .id = "", .model_id = "", .timestamp = 0 },
        .steps = &.{},
    };
    try std.testing.expect(complete.isComplete());

    const incomplete = GenerateTextResult{
        .text = "",
        .content = &.{},
        .tool_calls = &.{},
        .tool_results = &.{},
        .finish_reason = .length,
        .usage = .{},
        .total_usage = .{},
        .response = .{ .id = "", .model_id = "", .timestamp = 0 },
        .steps = &.{},
    };
    try std.testing.expect(!incomplete.isComplete());
}

test "GenerateTextResult.totalTokens" {
    const result = GenerateTextResult{
        .text = "",
        .content = &.{},
        .tool_calls = &.{},
        .tool_results = &.{},
        .finish_reason = .stop,
        .usage = .{ .input_tokens = 10, .output_tokens = 5 },
        .total_usage = .{ .input_tokens = 100, .output_tokens = 50 },
        .response = .{ .id = "", .model_id = "", .timestamp = 0 },
        .steps = &.{},
    };
    try std.testing.expectEqual(@as(u64, 150), result.totalTokens());
}

test "GenerateTextResult.hasToolCalls" {
    const no_tools = GenerateTextResult{
        .text = "",
        .content = &.{},
        .tool_calls = &.{},
        .tool_results = &.{},
        .finish_reason = .stop,
        .usage = .{},
        .total_usage = .{},
        .response = .{ .id = "", .model_id = "", .timestamp = 0 },
        .steps = &.{},
    };
    try std.testing.expect(!no_tools.hasToolCalls());

    const with_tools = GenerateTextResult{
        .text = "",
        .content = &.{},
        .tool_calls = &[_]ToolCall{.{
            .tool_call_id = "1",
            .tool_name = "test",
            .input = .{ .string = "{}" },
        }},
        .tool_results = &.{},
        .finish_reason = .tool_calls,
        .usage = .{},
        .total_usage = .{},
        .response = .{ .id = "", .model_id = "", .timestamp = 0 },
        .steps = &.{},
    };
    try std.testing.expect(with_tools.hasToolCalls());
}
