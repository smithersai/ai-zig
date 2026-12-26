const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");

const config_mod = @import("mistral-config.zig");
const options_mod = @import("mistral-options.zig");
const map_finish = @import("map-mistral-finish-reason.zig");
const prepare_tools = @import("mistral-prepare-tools.zig");

/// Mistral Chat Language Model
pub const MistralChatLanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.MistralConfig,

    /// Create a new Mistral chat language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.MistralConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
            .config = config,
        };
    }

    /// Get the model ID
    pub fn getModelId(self: *const Self) []const u8 {
        return self.model_id;
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        return self.config.provider;
    }

    /// Generate content (non-streaming)
    pub fn doGenerate(
        self: *const Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const success = self.doGenerateInternal(arena.allocator(), result_allocator, call_options) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        callback(callback_context, .{ .success = success });
    }

    fn doGenerateInternal(
        self: *const Self,
        request_allocator: std.mem.Allocator,
        result_allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !lm.LanguageModelV3.GenerateSuccess {
        const request = try self.buildRequest(request_allocator, call_options);
        const url = try config_mod.buildChatCompletionsUrl(request_allocator, self.config.base_url);
        const response_body = try self.config.postJson(request_allocator, url, request.body, call_options.headers, call_options.error_diagnostic);
        const response = std.json.parseFromSliceLeaky(ChatResponse, request_allocator, response_body, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return error.InvalidResponse;
        };

        // The response lives in the request arena, so the result needs its own copies
        var content = std.ArrayList(lm.LanguageModelV3Content).empty;
        var finish_reason: lm.LanguageModelV3FinishReason = .stop;
        if (response.choices.len > 0) {
            const choice = response.choices[0];
            if (choice.message.content) |value| {
                if (value == .string and value.string.len > 0) {
                    try content.append(result_allocator, .{ .text = .{ .text = try result_allocator.dupe(u8, value.string) } });
                }
            }
            for (choice.message.tool_calls orelse &.{}) |call| {
                try content.append(result_allocator, .{ .tool_call = try call.copy(result_allocator) });
            }
            if (choice.finish_reason) |reason| finish_reason = map_finish.mapMistralFinishReason(reason);
        }

        const usage = response.usage orelse Usage{};
        return .{
            .content = try content.toOwnedSlice(result_allocator),
            .finish_reason = finish_reason,
            .usage = lm.LanguageModelV3Usage.initWithTotals(usage.prompt_tokens, usage.completion_tokens),
            .warnings = try shared.SharedV3Warning.cloneSlice(result_allocator, request.warnings),
        };
    }

    const Usage = struct { prompt_tokens: u64 = 0, completion_tokens: u64 = 0 };

    /// The message of a response, or the part of it in one stream chunk
    const Message = struct { content: ?std.json.Value = null, tool_calls: ?[]const ToolCall = null };

    /// Each tool call arrives complete, also in a stream
    const ToolCall = struct {
        id: ?[]const u8 = null,
        /// Arguments are either a JSON string or an object
        function: struct { name: []const u8, arguments: std.json.Value = .{ .string = "{}" } },

        /// Copy the call into `allocator`, with a generated ID if it has none
        fn copy(self: ToolCall, allocator: std.mem.Allocator) !lm.LanguageModelV3ToolCall {
            return .{
                .tool_call_id = if (self.id) |id| try allocator.dupe(u8, id) else try provider_utils.generateId(allocator),
                .tool_name = try allocator.dupe(u8, self.function.name),
                .input = switch (self.function.arguments) {
                    .string => |text| try allocator.dupe(u8, text),
                    else => |value| try std.json.Stringify.valueAlloc(allocator, value, .{}),
                },
            };
        }
    };

    /// Non-streaming response
    const ChatResponse = struct {
        choices: []const Choice = &.{},
        usage: ?Usage = null,

        const Choice = struct { message: Message = .{}, finish_reason: ?[]const u8 = null };
    };

    /// Stream state for SSE parsing (OpenAI-compatible format)
    const StreamChunk = struct {
        choices: []const Choice = &.{},
        usage: ?Usage = null,

        const Choice = struct { delta: Message = .{}, finish_reason: ?[]const u8 = null };
    };

    const StreamState = struct {
        callbacks: lm.LanguageModelV3.StreamCallbacks,
        /// Allocates what the emitted parts refer to
        result_allocator: std.mem.Allocator,
        is_text_active: bool = false,
        finish_reason: lm.LanguageModelV3FinishReason = .unknown,
        usage: lm.LanguageModelV3Usage = lm.LanguageModelV3Usage.init(),
        failure: ?anyerror = null,

        fn onEvent(ctx: ?*anyopaque, event: provider_utils.EventSourceParser.Event) void {
            const self: *StreamState = @ptrCast(@alignCast(ctx.?));
            if (self.failure != null) return;
            self.processData(event.data) catch |err| {
                self.failure = err;
            };
        }

        fn emit(self: *StreamState, part: lm.LanguageModelV3StreamPart) void {
            self.callbacks.on_part(self.callbacks.ctx, part);
        }

        fn emitText(self: *StreamState, text: []const u8) void {
            if (text.len == 0) return;
            if (!self.is_text_active) {
                self.is_text_active = true;
                self.emit(.{ .text_start = .{ .id = "text-0" } });
            }
            self.emit(.{ .text_delta = .{ .id = "text-0", .delta = text } });
        }

        fn emitToolCall(self: *StreamState, id: []const u8, name: []const u8, input: []const u8) void {
            self.emit(.{ .tool_input_start = .{ .id = id, .tool_name = name } });
            self.emit(.{ .tool_input_delta = .{ .id = id, .delta = input } });
            self.emit(.{ .tool_input_end = .{ .id = id } });
            self.emit(.{ .tool_call = .{ .tool_call_id = id, .tool_name = name, .input = input } });
        }

        fn finish(self: *StreamState) void {
            if (self.is_text_active) self.emit(.{ .text_end = .{ .id = "text-0" } });
            self.emit(.{ .finish = .{ .finish_reason = self.finish_reason, .usage = self.usage } });
            self.callbacks.on_complete(self.callbacks.ctx, null);
        }

        fn processData(self: *StreamState, data: []const u8) !void {
            const chunk = std.json.parseFromSliceLeaky(StreamChunk, self.result_allocator, data, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.emit(.{ .@"error" = .{ .err = err, .message = "Failed to parse SSE chunk JSON" } });
                return;
            };

            if (chunk.usage) |usage| {
                self.usage.input_tokens.total = usage.prompt_tokens;
                self.usage.output_tokens.total = usage.completion_tokens;
            }
            if (chunk.choices.len == 0) return;
            const choice = chunk.choices[0];
            if (choice.delta.content) |content| {
                if (content == .string) self.emitText(content.string);
            }
            for (choice.delta.tool_calls orelse &.{}) |call| {
                const tool_call = try call.copy(self.result_allocator);
                self.emitToolCall(tool_call.tool_call_id, tool_call.tool_name, tool_call.input);
            }
            if (choice.finish_reason) |reason| self.finish_reason = map_finish.mapMistralFinishReason(reason);
        }
    };

    /// Stream a response
    pub fn doStream(
        self: *const Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        self.doStreamInternal(arena.allocator(), result_allocator, call_options, callbacks) catch |err| {
            callbacks.on_error(callbacks.ctx, err);
        };
    }

    fn doStreamInternal(
        self: *const Self,
        request_allocator: std.mem.Allocator,
        result_allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) !void {
        const url = try config_mod.buildChatCompletionsUrl(request_allocator, self.config.base_url);
        const request = try self.buildRequest(request_allocator, call_options);
        callbacks.on_part(callbacks.ctx, .{ .stream_start = .{
            .warnings = try shared.SharedV3Warning.cloneSlice(result_allocator, request.warnings),
        } });
        var body = request.body;
        try body.object.put(request_allocator, "stream", .{ .bool = true });
        var state = StreamState{ .callbacks = callbacks, .result_allocator = result_allocator };
        try provider_utils.postEventStream(self.config.http_client orelse return error.NoHttpClient, request_allocator, .{
            .url = url,
            .headers = try self.config.requestHeaders(request_allocator, call_options.headers),
            .body = try std.json.Stringify.valueAlloc(request_allocator, body, .{}),
            .provider = self.config.provider,
            .diagnostic = call_options.error_diagnostic,
        }, StreamState.onEvent, &state);
        if (state.failure) |err| return err;
        state.finish();
    }

    const PreparedRequest = struct {
        body: std.json.Value,
        warnings: []const shared.SharedV3Warning,
    };

    /// Build the request body for the chat completions API
    fn buildRequest(
        self: *const Self,
        allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !PreparedRequest {
        var body = std.json.ObjectMap.empty;
        var warnings = std.ArrayList(shared.SharedV3Warning).empty;

        // Add model ID
        try body.put(allocator, "model", .{ .string = self.model_id });

        // Build messages
        var messages = std.json.Array.init(allocator);

        for (call_options.prompt) |msg| {
            switch (msg.role) {
                .system => {
                    var message = std.json.ObjectMap.empty;
                    try message.put(allocator, "role", .{ .string = "system" });
                    try message.put(allocator, "content", .{ .string = msg.content.system });
                    try messages.append(.{ .object = message });
                },
                .user => {
                    var message = std.json.ObjectMap.empty;
                    try message.put(allocator, "role", .{ .string = "user" });

                    // Check if we need array content (images, etc.)
                    var has_non_text = false;
                    for (msg.content.user) |part| {
                        switch (part) {
                            .file => {
                                has_non_text = true;
                                break;
                            },
                            else => {},
                        }
                    }

                    if (has_non_text) {
                        var content = std.json.Array.init(allocator);
                        for (msg.content.user) |part| {
                            switch (part) {
                                .text => |t| {
                                    var text_obj = std.json.ObjectMap.empty;
                                    try text_obj.put(allocator, "type", .{ .string = "text" });
                                    try text_obj.put(allocator, "text", .{ .string = t.text });
                                    try content.append(.{ .object = text_obj });
                                },
                                .file => |f| {
                                    {
                                        const mt = f.media_type;
                                        if (std.mem.startsWith(u8, mt, "image/")) {
                                            var image_obj = std.json.ObjectMap.empty;
                                            try image_obj.put(allocator, "type", .{ .string = "image_url" });

                                            var url_obj = std.json.ObjectMap.empty;
                                            switch (f.data) {
                                                .base64 => |data| {
                                                    const data_url = try std.fmt.allocPrint(
                                                        allocator,
                                                        "data:{s};base64,{s}",
                                                        .{ mt, data },
                                                    );
                                                    try url_obj.put(allocator, "url", .{ .string = data_url });
                                                },
                                                .url => |url| {
                                                    try url_obj.put(allocator, "url", .{ .string = url });
                                                },
                                                else => {},
                                            }
                                            try image_obj.put(allocator, "image_url", .{ .object = url_obj });
                                            try content.append(.{ .object = image_obj });
                                        }
                                    }
                                },
                            }
                        }
                        try message.put(allocator, "content", .{ .array = content });
                    } else {
                        // Simple text content
                        var text_parts = std.ArrayList([]const u8).empty;
                        for (msg.content.user) |part| {
                            switch (part) {
                                .text => |t| try text_parts.append(allocator, t.text),
                                else => {},
                            }
                        }
                        const joined = try std.mem.join(allocator, "", text_parts.items);
                        try message.put(allocator, "content", .{ .string = joined });
                    }

                    try messages.append(.{ .object = message });
                },
                .assistant => {
                    var message = std.json.ObjectMap.empty;
                    try message.put(allocator, "role", .{ .string = "assistant" });

                    var text_content = std.ArrayList([]const u8).empty;
                    var tool_calls = std.json.Array.init(allocator);

                    for (msg.content.assistant) |part| {
                        switch (part) {
                            .text => |t| try text_content.append(allocator, t.text),
                            .tool_call => |tc| {
                                var tool_call = std.json.ObjectMap.empty;
                                try tool_call.put(allocator, "id", .{ .string = tc.tool_call_id });
                                try tool_call.put(allocator, "type", .{ .string = "function" });

                                var func = std.json.ObjectMap.empty;
                                try func.put(allocator, "name", .{ .string = tc.tool_name });
                                try func.put(allocator, "arguments", .{ .string = try std.json.Stringify.valueAlloc(allocator, tc.input, .{}) });
                                try tool_call.put(allocator, "function", .{ .object = func });

                                try tool_calls.append(.{ .object = tool_call });
                            },
                            else => {},
                        }
                    }

                    if (text_content.items.len > 0) {
                        const joined = try std.mem.join(allocator, "", text_content.items);
                        try message.put(allocator, "content", .{ .string = joined });
                    }
                    if (tool_calls.items.len > 0) {
                        try message.put(allocator, "tool_calls", .{ .array = tool_calls });
                    }

                    try messages.append(.{ .object = message });
                },
                .tool => {
                    for (msg.content.tool) |part| {
                        var message = std.json.ObjectMap.empty;
                        try message.put(allocator, "role", .{ .string = "tool" });
                        try message.put(allocator, "tool_call_id", .{ .string = part.tool_call_id });

                        const output_text = switch (part.output) {
                            .text => |t| t.value,
                            .json => |j| try j.value.stringify(allocator),
                            .error_text => |e| e.value,
                            .error_json => |e| try e.value.stringify(allocator),
                            .execution_denied => |d| d.reason orelse "Execution denied",
                            .content => "Content output not yet supported",
                        };
                        try message.put(allocator, "content", .{ .string = output_text });

                        try messages.append(.{ .object = message });
                    }
                },
            }
        }

        try body.put(allocator, "messages", .{ .array = messages });

        // Add inference config
        if (call_options.max_output_tokens) |max_tokens| {
            try body.put(allocator, "max_tokens", .{ .integer = try provider_utils.safeCast(i64, max_tokens) });
        }
        if (call_options.temperature) |temp| {
            try body.put(allocator, "temperature", .{ .float = temp });
        }
        if (call_options.top_p) |top_p| {
            try body.put(allocator, "top_p", .{ .float = top_p });
        }
        if (call_options.seed) |seed| {
            try body.put(allocator, "random_seed", .{ .integer = try provider_utils.safeCast(i64, seed) });
        }

        // Add tools if present
        if (call_options.tools) |tools| {
            const prepared = try prepare_tools.prepareTools(allocator, tools, call_options.tool_choice);
            try warnings.appendSlice(allocator, prepared.warnings);
            if (prepared.tools) |t| {
                const tools_json = try prepare_tools.serializeToolsToJson(allocator, t);
                try body.put(allocator, "tools", tools_json);
                if (prepared.tool_choice) |tc| {
                    try body.put(allocator, "tool_choice", .{ .string = tc.toString() });
                }
            }
        }

        return .{ .body = .{ .object = body }, .warnings = warnings.items };
    }

    /// Get supported URLs (stub implementation)
    pub fn getSupportedUrls(
        self: *const Self,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        _ = self;
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
    }

    /// Convert to LanguageModelV3 interface
    pub fn asLanguageModel(self: *Self) lm.LanguageModelV3 {
        return lm.asLanguageModel(Self, self);
    }
};

test "MistralChatLanguageModel init" {
    const allocator = std.testing.allocator;

    var model = MistralChatLanguageModel.init(
        allocator,
        "mistral-large-latest",
        .{ .base_url = "https://api.mistral.ai/v1" },
    );

    try std.testing.expectEqualStrings("mistral-large-latest", model.getModelId());
    try std.testing.expectEqualStrings("mistral", model.getProvider());
}

/// Keeps the warnings of a generated or streamed response
const WarningLog = struct {
    warnings: []const shared.SharedV3Warning = &.{},
    failure: ?anyerror = null,

    fn callbacks(self: *WarningLog) lm.LanguageModelV3.StreamCallbacks {
        return .{ .on_part = onPart, .on_error = onError, .on_complete = onComplete, .ctx = self };
    }

    fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
        const self: *WarningLog = @ptrCast(@alignCast(ctx.?));
        switch (result) {
            .success => |success| self.warnings = success.warnings,
            .failure => |err| self.failure = err,
        }
    }

    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self: *WarningLog = @ptrCast(@alignCast(ctx.?));
        if (part == .stream_start) self.warnings = part.stream_start.warnings;
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *WarningLog = @ptrCast(@alignCast(ctx.?));
        self.failure = err;
    }

    fn onComplete(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {}
};

test "a tool that is not sent is reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mock = provider_utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"id":"1","object":"chat.completion","created":0,"model":"m","choices":[{"index":0,"message":{"role":"assistant","content":"hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}}
    });
    mock.setStreamingChunks(&.{"data: {\"id\":\"1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\n"});
    const tools = [_]lm.LanguageModelV3CallOptions.Tool{
        .{ .provider = .{ .id = "openai.web_search", .name = "web_search", .args = .init(a) } },
    };
    // The storage stays mapped, so a warning that still points into it reads zeros.
    const storage = try a.alloc(u8, 256 * 1024);
    for ([_]bool{ false, true }) |stream| {
        var requests = std.heap.FixedBufferAllocator.init(storage);
        var model = MistralChatLanguageModel.init(requests.allocator(), "mistral-large-latest", .{ .base_url = "https://fixture.invalid/v1", .http_client = mock.asInterface() });
        var log: WarningLog = .{};
        const options: lm.LanguageModelV3CallOptions = .{ .prompt = &.{}, .tools = &tools, .tool_choice = .required };
        if (stream) {
            model.asLanguageModel().doStream(options, a, log.callbacks());
        } else {
            model.asLanguageModel().doGenerate(options, a, WarningLog.onResult, &log);
        }
        @memset(storage, 0);
        try std.testing.expectEqual(null, log.failure);
        const body = try std.json.parseFromSliceLeaky(std.json.Value, a, mock.lastRequest().?.body.?, .{});
        try std.testing.expectEqual(1, log.warnings.len);
        try std.testing.expectEqualStrings("provider-defined tool openai.web_search", log.warnings[0].unsupported.feature);
        try std.testing.expect(!body.object.contains("tools"));
        try std.testing.expect(!body.object.contains("tool_choice"));
    }
}

/// Keeps the outcome of one `doGenerate` call
const GenerateLog = struct {
    result: ?lm.LanguageModelV3.GenerateResult = null,

    fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
        const self: *GenerateLog = @ptrCast(@alignCast(ctx.?));
        self.result = result;
    }
};

/// Generate from a mocked response body, then wipe the memory the request used
fn generateFrom(arena: std.mem.Allocator, body: []const u8) !lm.LanguageModelV3.GenerateResult {
    var mock = provider_utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body = body });
    // The storage stays mapped, so a result that still points into it reads zeros.
    const storage = try arena.alloc(u8, 256 * 1024);
    var requests = std.heap.FixedBufferAllocator.init(storage);
    var model = MistralChatLanguageModel.init(requests.allocator(), "mistral-large-latest", .{ .base_url = "https://fixture.invalid/v1", .http_client = mock.asInterface() });
    const prompt = [_]lm.LanguageModelV3Message{try lm.userTextMessage(arena, "Weather?")};
    var log = GenerateLog{};
    model.asLanguageModel().doGenerate(.{ .prompt = &prompt }, arena, GenerateLog.onResult, &log);
    @memset(storage, 0);
    return log.result orelse error.NoResult;
}

test "generated text outlives the request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try generateFrom(arena.allocator(),
        \\{"id":"1","choices":[{"index":0,"message":{"role":"assistant","content":"Hello","tool_calls":null},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}
    );
    try std.testing.expectEqual(1, result.success.content.len);
    try std.testing.expectEqualStrings("Hello", result.success.content[0].text.text);
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.stop, result.success.finish_reason);
    try std.testing.expectEqual(3, result.success.usage.input_tokens.total.?);
    try std.testing.expectEqual(2, result.success.usage.output_tokens.total.?);
}

test "generated tool calls are returned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try generateFrom(arena.allocator(),
        \\{"id":"1","choices":[{"index":0,"message":{"role":"assistant","content":"","tool_calls":[
        \\{"id":"call-1","type":"function","function":{"name":"weather","arguments":"{\"city\":\"Oslo\"}"}},
        \\{"function":{"name":"time","arguments":{"zone":"CET"}}}
        \\]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}
    );
    const content = result.success.content;
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.tool_calls, result.success.finish_reason);
    try std.testing.expectEqual(2, content.len);
    try std.testing.expectEqualStrings("call-1", content[0].tool_call.tool_call_id);
    try std.testing.expectEqualStrings("weather", content[0].tool_call.tool_name);
    try std.testing.expectEqualStrings("{\"city\":\"Oslo\"}", content[0].tool_call.input);
    try std.testing.expect(content[1].tool_call.tool_call_id.len > 0);
    try std.testing.expectEqualStrings("time", content[1].tool_call.tool_name);
    try std.testing.expectEqualStrings("{\"zone\":\"CET\"}", content[1].tool_call.input);
}

test "a generated response of the wrong shape fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try generateFrom(arena.allocator(), "[]");
    try std.testing.expectEqual(error.InvalidResponse, result.failure);
}
