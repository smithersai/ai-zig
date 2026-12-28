const std = @import("std");
const lm = @import("provider").language_model;
const provider_utils = @import("provider-utils");
const compatible = @import("openai-compatible");

const config_mod = @import("groq-config.zig");
const options_mod = @import("groq-options.zig");
const map_finish = @import("map-groq-finish-reason.zig");

/// Groq Chat Language Model
/// Uses OpenAI-compatible API
pub const GroqChatLanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.GroqConfig,

    /// Create a new Groq chat language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.GroqConfig,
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

    /// Get supported URLs (Groq doesn't support URL-based inputs)
    pub fn getSupportedUrls(
        self: *const Self,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        callback_context: ?*anyopaque,
    ) void {
        _ = self;
        // Groq doesn't support URL-based inputs, return empty map
        const urls = std.StringHashMap([]const []const u8).init(allocator);
        callback(callback_context, .{ .success = urls });
    }

    /// Groq uses the OpenAI chat completions protocol with its own endpoint and headers.
    pub fn doGenerate(
        self: *Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const client = self.config.http_client orelse {
            callback(callback_context, .{ .failure = error.NoHttpClient });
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
        _: *Self,
        _: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        callbacks.on_error(callbacks.ctx, error.UnsupportedStreaming);
    }

    /// Build the request body (OpenAI format)
    fn buildRequestBody(
        self: *Self,
        allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !std.json.Value {
        var body = std.json.ObjectMap.empty;

        // Add model ID
        try body.put(allocator, "model", .{ .string = self.model_id });

        // Build messages (OpenAI format)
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
                                // Stringify the JsonValue to a JSON string
                                const input_str = try tc.input.stringify(allocator);
                                try func.put(allocator, "arguments", .{ .string = input_str });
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
            try body.put(allocator, "seed", .{ .integer = try provider_utils.safeCast(i64, seed) });
        }

        // Add stop sequences
        if (call_options.stop_sequences) |stops| {
            var stops_array = std.json.Array.init(allocator);
            for (stops) |stop| {
                try stops_array.append(.{ .string = stop });
            }
            try body.put(allocator, "stop", .{ .array = stops_array });
        }

        // Add tools if present (OpenAI format)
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
                        // Convert JsonValue to std.json.Value
                        const std_json_schema = try func.input_schema.toStdJson(allocator);
                        try func_obj.put(allocator, "parameters", std_json_schema);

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

    /// Convert to LanguageModelV3 interface
    pub fn asLanguageModel(self: *Self) lm.LanguageModelV3 {
        return .{
            .vtable = &vtable,
            .impl = self,
        };
    }

    const vtable = lm.LanguageModelV3.VTable{
        .doGenerate = doGenerateVtable,
        .doStream = doStreamVtable,
        .getModelId = getModelIdVtable,
        .getProvider = getProviderVtable,
        .getSupportedUrls = getSupportedUrlsVtable,
    };

    fn doGenerateVtable(
        impl: *anyopaque,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.doGenerate(call_options, result_allocator, callback, callback_context);
    }

    fn doStreamVtable(
        impl: *anyopaque,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.doStream(call_options, result_allocator, callbacks);
    }

    fn getModelIdVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getModelId();
    }

    fn getProviderVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getProvider();
    }

    fn getSupportedUrlsVtable(
        impl: *anyopaque,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.getSupportedUrls(allocator, callback, callback_context);
    }
};

test "GroqChatLanguageModel init" {
    const allocator = std.testing.allocator;

    var model = GroqChatLanguageModel.init(
        allocator,
        "llama-3.3-70b-versatile",
        .{ .base_url = "https://api.groq.com/openai/v1" },
    );

    try std.testing.expectEqualStrings("llama-3.3-70b-versatile", model.getModelId());
    try std.testing.expectEqualStrings("groq", model.getProvider());
}

test "GroqChatLanguageModel init with custom config" {
    const allocator = std.testing.allocator;

    var model = GroqChatLanguageModel.init(
        allocator,
        "custom-model",
        .{
            .provider = "groq.custom",
            .base_url = "https://custom.groq.com",
        },
    );

    try std.testing.expectEqualStrings("custom-model", model.getModelId());
    try std.testing.expectEqualStrings("groq.custom", model.getProvider());
}

test "GroqChatLanguageModel getModelId and getProvider" {
    const allocator = std.testing.allocator;

    var model = GroqChatLanguageModel.init(
        allocator,
        "test-model-id",
        .{},
    );

    try std.testing.expectEqualStrings("test-model-id", model.getModelId());
    try std.testing.expectEqualStrings("groq", model.getProvider());
}

test "GroqChatLanguageModel asLanguageModel interface" {
    const allocator = std.testing.allocator;

    var model = GroqChatLanguageModel.init(
        allocator,
        "llama-3.3-70b-versatile",
        .{},
    );

    const lang_model = model.asLanguageModel();
    // Just verify we can get the model ID and provider through the interface
    try std.testing.expectEqualStrings("llama-3.3-70b-versatile", lang_model.getModelId());
    try std.testing.expectEqualStrings("groq", lang_model.getProvider());
}

test "GroqChatLanguageModel multiple instances with different models" {
    const allocator = std.testing.allocator;

    var model1 = GroqChatLanguageModel.init(allocator, "llama-3.3-70b-versatile", .{});
    var model2 = GroqChatLanguageModel.init(allocator, "llama-3.1-8b-instant", .{});
    var model3 = GroqChatLanguageModel.init(allocator, "gemma2-9b-it", .{});

    try std.testing.expectEqualStrings("llama-3.3-70b-versatile", model1.getModelId());
    try std.testing.expectEqualStrings("llama-3.1-8b-instant", model2.getModelId());
    try std.testing.expectEqualStrings("gemma2-9b-it", model3.getModelId());

    try std.testing.expectEqualStrings("groq", model1.getProvider());
    try std.testing.expectEqualStrings("groq", model2.getProvider());
    try std.testing.expectEqualStrings("groq", model3.getProvider());
}

test "GroqChatLanguageModel buildRequestBody with simple prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = GroqChatLanguageModel.init(allocator, "test-model", .{});

    const user_parts = [_]lm.language_model_v3_prompt.UserPart{
        .{ .text = .{ .text = "Hello" } },
    };

    const prompt = [_]lm.LanguageModelV3Message{
        .{
            .role = .user,
            .content = .{ .user = &user_parts },
        },
    };

    const call_options = lm.LanguageModelV3CallOptions{
        .prompt = &prompt,
        .max_output_tokens = null,
        .temperature = null,
        .top_p = null,
        .top_k = null,
        .seed = null,
        .headers = null,
        .stop_sequences = null,
        .tools = null,
    };

    const request_body = try model.buildRequestBody(allocator, call_options);

    try std.testing.expect(request_body == .object);
    const model_val = request_body.object.get("model");
    try std.testing.expect(model_val != null);
    try std.testing.expectEqualStrings("test-model", model_val.?.string);
}

test "GroqChatLanguageModel buildRequestBody with max_tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = GroqChatLanguageModel.init(allocator, "test-model", .{});

    const user_parts = [_]lm.language_model_v3_prompt.UserPart{
        .{ .text = .{ .text = "Hello" } },
    };

    const prompt = [_]lm.LanguageModelV3Message{
        .{
            .role = .user,
            .content = .{ .user = &user_parts },
        },
    };

    const call_options = lm.LanguageModelV3CallOptions{
        .prompt = &prompt,
        .max_output_tokens = 100,
        .temperature = null,
        .top_p = null,
        .top_k = null,
        .seed = null,
        .headers = null,
        .stop_sequences = null,
        .tools = null,
    };

    const request_body = try model.buildRequestBody(allocator, call_options);

    try std.testing.expect(request_body == .object);
    const max_tokens = request_body.object.get("max_tokens");
    try std.testing.expect(max_tokens != null);
    try std.testing.expectEqual(@as(i64, 100), max_tokens.?.integer);
}

test "GroqChatLanguageModel buildRequestBody with temperature and top_p" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = GroqChatLanguageModel.init(allocator, "test-model", .{});

    const user_parts = [_]lm.language_model_v3_prompt.UserPart{
        .{ .text = .{ .text = "Hello" } },
    };

    const prompt = [_]lm.LanguageModelV3Message{
        .{
            .role = .user,
            .content = .{ .user = &user_parts },
        },
    };

    const call_options = lm.LanguageModelV3CallOptions{
        .prompt = &prompt,
        .max_output_tokens = null,
        .temperature = 0.7,
        .top_p = 0.9,
        .top_k = null,
        .seed = null,
        .headers = null,
        .stop_sequences = null,
        .tools = null,
    };

    const request_body = try model.buildRequestBody(allocator, call_options);

    try std.testing.expect(request_body == .object);

    const temperature = request_body.object.get("temperature");
    try std.testing.expect(temperature != null);
    try std.testing.expectApproxEqRel(@as(f64, 0.7), temperature.?.float, 0.0001);

    const top_p = request_body.object.get("top_p");
    try std.testing.expect(top_p != null);
    try std.testing.expectApproxEqRel(@as(f64, 0.9), top_p.?.float, 0.0001);
}

test "GroqChatLanguageModel buildRequestBody with seed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = GroqChatLanguageModel.init(allocator, "test-model", .{});

    const user_parts = [_]lm.language_model_v3_prompt.UserPart{
        .{ .text = .{ .text = "Hello" } },
    };

    const prompt = [_]lm.LanguageModelV3Message{
        .{
            .role = .user,
            .content = .{ .user = &user_parts },
        },
    };

    const call_options = lm.LanguageModelV3CallOptions{
        .prompt = &prompt,
        .max_output_tokens = null,
        .temperature = null,
        .top_p = null,
        .top_k = null,
        .seed = 42,
        .headers = null,
        .stop_sequences = null,
        .tools = null,
    };

    const request_body = try model.buildRequestBody(allocator, call_options);

    try std.testing.expect(request_body == .object);
    const seed = request_body.object.get("seed");
    try std.testing.expect(seed != null);
    try std.testing.expectEqual(@as(i64, 42), seed.?.integer);
}

test "GroqChatLanguageModel buildRequestBody with stop sequences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = GroqChatLanguageModel.init(allocator, "test-model", .{});

    const user_parts = [_]lm.language_model_v3_prompt.UserPart{
        .{ .text = .{ .text = "Hello" } },
    };

    const prompt = [_]lm.LanguageModelV3Message{
        .{
            .role = .user,
            .content = .{ .user = &user_parts },
        },
    };

    const stops = [_][]const u8{ "END", "STOP" };

    const call_options = lm.LanguageModelV3CallOptions{
        .prompt = &prompt,
        .max_output_tokens = null,
        .temperature = null,
        .top_p = null,
        .top_k = null,
        .seed = null,
        .headers = null,
        .stop_sequences = &stops,
        .tools = null,
    };

    const request_body = try model.buildRequestBody(allocator, call_options);

    try std.testing.expect(request_body == .object);
    const stop = request_body.object.get("stop");
    try std.testing.expect(stop != null);
    try std.testing.expect(stop.?.array.items.len == 2);
}

test "GroqChatLanguageModel buildRequestBody with system message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = GroqChatLanguageModel.init(allocator, "test-model", .{});

    const user_parts = [_]lm.language_model_v3_prompt.UserPart{
        .{ .text = .{ .text = "Hello, " } },
        .{ .text = .{ .text = "世界" } },
    };

    const prompt = [_]lm.LanguageModelV3Message{
        .{
            .role = .system,
            .content = .{ .system = "You are a helpful assistant" },
        },
        .{
            .role = .user,
            .content = .{ .user = &user_parts },
        },
    };

    const call_options = lm.LanguageModelV3CallOptions{
        .prompt = &prompt,
        .max_output_tokens = null,
        .temperature = null,
        .top_p = null,
        .top_k = null,
        .seed = null,
        .headers = null,
        .stop_sequences = null,
        .tools = null,
    };

    const request_body = try model.buildRequestBody(allocator, call_options);

    try std.testing.expect(request_body == .object);
    const messages = request_body.object.get("messages");
    try std.testing.expect(messages != null);
    try std.testing.expect(messages.?.array.items.len == 2);

    const items = messages.?.array.items;
    try std.testing.expectEqualStrings("system", items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("You are a helpful assistant", items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("user", items[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("Hello, 世界", items[1].object.get("content").?.string);
}

test "Groq chat returns the configured transport response and reports failures" {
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
    var provider = @import("groq-provider.zig").createGroqWithSettings(std.testing.allocator, .{
        .base_url = "https://fixture.invalid/v1",
        .api_key = "fixture",
        .headers = headers,
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var chat = provider.languageModel("fixture-model");
    const model = chat.asLanguageModel();
    const options: lm.LanguageModelV3CallOptions = .{ .prompt = &.{lm.systemMessage("hello")} };
    var result: ?Result = null;
    mock.setResponse(.{ .body =
        \\{"choices":[{"message":{"role":"assistant","content":"fixture reply"},"finish_reason":"stop"}]}
    });
    model.doGenerate(options, arena.allocator(), Capture.save, &result);
    try std.testing.expectEqual(1, mock.requestCount());
    const sent = mock.lastRequest().?;
    try std.testing.expectEqualStrings("https://fixture.invalid/v1/chat/completions", sent.url);
    try std.testing.expectEqualStrings("Bearer fixture", sent.header("Authorization").?);
    try std.testing.expectEqualStrings("extra", sent.header("X-Test").?);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), sent.body.?, .{});
    try std.testing.expectEqualStrings("fixture-model", body.object.get("model").?.string);
    try std.testing.expectEqualStrings("hello", body.object.get("messages").?.array.items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("fixture reply", result.?.success.content[0].text.text);

    result = null;
    mock.setResponse(.{ .status_code = 429 });
    model.doGenerate(options, arena.allocator(), Capture.save, &result);
    try std.testing.expectEqual(error.ApiCallError, result.?.failure);
    result = null;
    chat.config.http_client = null;
    model.doGenerate(options, arena.allocator(), Capture.save, &result);
    try std.testing.expectEqual(error.NoHttpClient, result.?.failure);
    try std.testing.expectEqual(2, mock.requestCount());
}

test "Groq chat rejects streaming without fabricated completions" {
    const Probe = struct {
        fn fail(ctx: ?*anyopaque, err: anyerror) void {
            const out: *?anyerror = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(out.* == null);
            out.* = err;
        }
        fn part(_: ?*anyopaque, _: lm.LanguageModelV3StreamPart) void {
            @panic("unexpected stream part");
        }
        fn complete(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
            @panic("unexpected completion");
        }
    };
    var chat = GroqChatLanguageModel.init(std.testing.allocator, "chat", .{});
    var failure: ?anyerror = null;
    chat.asLanguageModel().doStream(.{ .prompt = &.{} }, std.testing.allocator, .{
        .ctx = &failure,
        .on_part = Probe.part,
        .on_error = Probe.fail,
        .on_complete = Probe.complete,
    });
    try std.testing.expectEqual(error.UnsupportedStreaming, failure.?);
}
