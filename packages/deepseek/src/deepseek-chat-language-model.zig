const std = @import("std");
const lm = @import("provider").language_model;
const provider_utils = @import("provider-utils");
const compatible = @import("openai-compatible");

const config_mod = @import("deepseek-config.zig");
const options_mod = @import("deepseek-options.zig");
const map_finish = @import("map-deepseek-finish-reason.zig");

/// DeepSeek Chat Language Model
/// Uses OpenAI-compatible API
pub const DeepSeekChatLanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.DeepSeekConfig,

    /// Create a new DeepSeek chat language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.DeepSeekConfig,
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

    /// DeepSeek uses the OpenAI chat completions protocol with its own endpoint and headers.
    pub fn doGenerate(
        self: *const Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const client = self.config.http_client orelse {
            callback(callback_context, .{ .failure = error.UnsupportedGeneration });
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const headers = if (self.config.headers_fn) |get| get(&self.config, arena.allocator()) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        } else self.config.headers;
        var model = compatible.OpenAICompatibleChatLanguageModel.init(self.allocator, self.model_id, .{
            .provider = self.config.provider,
            .base_url = self.config.base_url,
            .http_client = client,
            .headers = headers,
            .api_key = if (self.config.headers_fn == null) self.config.api_key else null,
            .generate_id = self.config.generate_id,
        });
        model.doGenerate(call_options, result_allocator, callback, callback_context);
    }

    pub fn doStream(
        _: *const Self,
        _: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        callbacks.on_error(callbacks.ctx, error.UnsupportedStreaming);
    }

    /// Build the request body (OpenAI format)
    fn buildRequestBody(
        self: *const Self,
        allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !std.json.Value {
        var body = std.json.ObjectMap.empty;

        try body.put(allocator, "model", .{ .string = self.model_id });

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

                    var text_parts = std.ArrayList([]const u8).empty;
                    for (msg.content.user) |part| {
                        switch (part) {
                            .text => |t| try text_parts.append(allocator, t.text),
                            else => {},
                        }
                    }
                    const joined = try std.mem.join(allocator, "", text_parts.items);
                    try message.put(allocator, "content", .{ .string = joined });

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
                                try func.put(allocator, "arguments", .{ .string = try tc.input.stringify(allocator) });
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

        if (call_options.max_output_tokens) |max_tokens| {
            try body.put(allocator, "max_tokens", .{ .integer = try provider_utils.safeCast(i64, max_tokens) });
        }
        if (call_options.temperature) |temp| {
            try body.put(allocator, "temperature", .{ .float = temp });
        }
        if (call_options.top_p) |top_p| {
            try body.put(allocator, "top_p", .{ .float = top_p });
        }

        if (call_options.stop_sequences) |stops| {
            var stops_array = std.json.Array.init(allocator);
            for (stops) |stop| {
                try stops_array.append(.{ .string = stop });
            }
            try body.put(allocator, "stop", .{ .array = stops_array });
        }

        if (call_options.tools) |tools| {
            var tools_array = std.json.Array.init(allocator);
            for (tools) |tool| {
                switch (tool) {
                    .function => |func| {
                        var tool_obj = std.json.ObjectMap.empty;
                        try tool_obj.put(allocator, "type", .{ .string = "function" });

                        var func_obj = std.json.ObjectMap.empty;
                        try func_obj.put(allocator, "name", .{ .string = func.name });
                        if (func.description) |desc| {
                            try func_obj.put(allocator, "description", .{ .string = desc });
                        }
                        try func_obj.put(allocator, "parameters", try func.input_schema.toStdJson(allocator));

                        try tool_obj.put(allocator, "function", .{ .object = func_obj });
                        try tools_array.append(.{ .object = tool_obj });
                    },
                    else => {},
                }
            }
            try body.put(allocator, "tools", .{ .array = tools_array });
        }

        return .{ .object = body };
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

test "DeepSeekChatLanguageModel init" {
    const allocator = std.testing.allocator;

    var model = DeepSeekChatLanguageModel.init(
        allocator,
        "deepseek-chat",
        .{ .base_url = "https://api.deepseek.com" },
    );

    try std.testing.expectEqualStrings("deepseek-chat", model.getModelId());
    try std.testing.expectEqualStrings("deepseek", model.getProvider());
}

test "DeepSeek builds nested tool schemas and serializes structured tool arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const model = DeepSeekChatLanguageModel.init(allocator, "chat", .{ .base_url = "https://example.invalid" });
    const schema = try @import("provider").JsonValue.parse(allocator, "{\"properties\":{\"x\":{\"type\":\"integer\"}}}");
    const args = try @import("provider").JsonValue.parse(allocator, "{\"x\":7}");
    const body = try model.buildRequestBody(allocator, .{
        .prompt = &.{.{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .tool_call = .{ .tool_call_id = "id", .tool_name = "count", .input = args } },
        } } }},
        .tools = &.{.{ .function = .{ .name = "count", .input_schema = schema } }},
    });
    const tool = body.object.get("tools").?.array.items[0].object.get("function").?.object;
    const properties = tool.get("parameters").?.object.get("properties").?.object;
    try std.testing.expectEqualStrings("integer", properties.get("x").?.object.get("type").?.string);
    const message = body.object.get("messages").?.array.items[0].object;
    const call = message.get("tool_calls").?.array.items[0].object.get("function").?.object;
    try std.testing.expectEqualStrings("{\"x\":7}", call.get("arguments").?.string);
}

test "DeepSeek chat forwards explicit settings and propagates response failures" {
    const Result = lm.LanguageModelV3.GenerateResult;
    const Capture = struct {
        fn save(ctx: ?*anyopaque, result: Result) void {
            const out: *?Result = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(out.* == null);
            out.* = result;
        }
    };
    var mock = provider_utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var headers = std.StringHashMap([]const u8).init(arena.allocator());
    try headers.put("X-Test", "extra");
    var provider = @import("deepseek-provider.zig").createDeepSeekWithSettings(std.testing.allocator, .{
        .base_url = "https://fixture.invalid/v1",
        .api_key = "explicit",
        .headers = headers,
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var chat = provider.languageModel("fixture-model");
    const model = chat.asLanguageModel();
    try std.testing.expectEqualStrings("deepseek.chat", model.getProvider());
    const options: lm.LanguageModelV3CallOptions = .{ .prompt = &.{lm.systemMessage("hello")} };
    var result: ?Result = null;
    mock.setResponse(.{ .body =
        \\{"choices":[{"message":{"role":"assistant","content":"fixture reply"},"finish_reason":"stop"}]}
    });
    model.doGenerate(options, arena.allocator(), Capture.save, &result);
    try std.testing.expectEqual(1, mock.requestCount());
    const sent = mock.lastRequest().?;
    try std.testing.expectEqualStrings("https://fixture.invalid/v1/chat/completions", sent.url);
    try std.testing.expectEqualStrings("Bearer explicit", sent.header("Authorization").?);
    try std.testing.expectEqualStrings("extra", sent.header("X-Test").?);
    try std.testing.expectEqualStrings("fixture reply", result.?.success.content[0].text.text);

    result = null;
    mock.setResponse(.{ .status_code = 429 });
    var overrides = std.StringHashMap([]const u8).init(arena.allocator());
    try overrides.put("x-test", "override");
    model.doGenerate(.{ .prompt = &.{}, .headers = overrides }, arena.allocator(), Capture.save, &result);
    try std.testing.expectEqual(error.ApiCallError, result.?.failure);
    try std.testing.expectEqualStrings("override", mock.lastRequest().?.header("X-Test").?);

    result = null;
    chat.config.http_client = null;
    model.doGenerate(options, arena.allocator(), Capture.save, &result);
    try std.testing.expectEqual(error.UnsupportedGeneration, result.?.failure);
    try std.testing.expectEqual(2, mock.requestCount());
}
