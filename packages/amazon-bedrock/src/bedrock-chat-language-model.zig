const std = @import("std");
const lm = @import("provider").language_model;
const provider_utils = @import("provider-utils");

const config_mod = @import("bedrock-config.zig");
const options_mod = @import("bedrock-options.zig");
const map_finish = @import("map-bedrock-finish-reason.zig");

/// Amazon Bedrock Chat Language Model
pub const BedrockChatLanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.BedrockConfig,

    /// Create a new Bedrock chat language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.BedrockConfig,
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

    /// This adapter has no generation transport. Never report a fabricated completion.
    pub fn doGenerate(
        _: *Self,
        _: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callback: *const fn (?lm.LanguageModelV3.GenerateResult, ?anyerror, ?*anyopaque) void,
        callback_context: ?*anyopaque,
    ) void {
        callback(null, error.UnsupportedGeneration, callback_context);
    }

    pub fn doStream(
        _: *Self,
        _: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        callbacks.on_error(callbacks.ctx, error.UnsupportedStreaming);
    }

    /// Build the request body for the Converse API
    fn buildRequestBody(
        self: *Self,
        allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !std.json.Value {
        var body = std.json.ObjectMap.empty;

        // Add model ID
        try body.put(allocator, "modelId", .{ .string = self.model_id });

        // Build messages
        var messages = std.json.Array.init(allocator);
        var system_content: ?[]const u8 = null;

        for (call_options.prompt) |msg| {
            switch (msg.role) {
                .system => {
                    system_content = msg.content.system;
                },
                .user => {
                    var message = std.json.ObjectMap.empty;
                    try message.put(allocator, "role", .{ .string = "user" });

                    var content = std.json.Array.init(allocator);
                    for (msg.content.user) |part| {
                        switch (part) {
                            .text => |t| {
                                var text_obj = std.json.ObjectMap.empty;
                                try text_obj.put(allocator, "text", .{ .string = t.text });
                                try content.append(.{ .object = text_obj });
                            },
                            .file => |f| {
                                if (!std.mem.startsWith(u8, f.media_type, "image/")) return error.UnsupportedFileType;
                                const bytes = (try f.data.getBase64(allocator)) orelse return error.UnsupportedImageUrl;
                                var source = std.json.ObjectMap.empty;
                                try source.put(allocator, "bytes", .{ .string = bytes });
                                var image_obj = std.json.ObjectMap.empty;
                                try image_obj.put(allocator, "format", .{ .string = f.media_type["image/".len..] });
                                try image_obj.put(allocator, "source", .{ .object = source });

                                var wrapper = std.json.ObjectMap.empty;
                                try wrapper.put(allocator, "image", .{ .object = image_obj });
                                try content.append(.{ .object = wrapper });
                            },
                        }
                    }

                    try message.put(allocator, "content", .{ .array = content });
                    try messages.append(.{ .object = message });
                },
                .assistant => {
                    var message = std.json.ObjectMap.empty;
                    try message.put(allocator, "role", .{ .string = "assistant" });

                    var content = std.json.Array.init(allocator);
                    for (msg.content.assistant) |part| {
                        switch (part) {
                            .text => |t| {
                                var text_obj = std.json.ObjectMap.empty;
                                try text_obj.put(allocator, "text", .{ .string = t.text });
                                try content.append(.{ .object = text_obj });
                            },
                            .tool_call => |tc| {
                                var tool_use = std.json.ObjectMap.empty;
                                try tool_use.put(allocator, "toolUseId", .{ .string = tc.tool_call_id });
                                try tool_use.put(allocator, "name", .{ .string = tc.tool_name });

                                try tool_use.put(allocator, "input", try tc.input.toStdJson(allocator));

                                var wrapper = std.json.ObjectMap.empty;
                                try wrapper.put(allocator, "toolUse", .{ .object = tool_use });
                                try content.append(.{ .object = wrapper });
                            },
                            else => {},
                        }
                    }

                    try message.put(allocator, "content", .{ .array = content });
                    try messages.append(.{ .object = message });
                },
                .tool => {
                    var message = std.json.ObjectMap.empty;
                    try message.put(allocator, "role", .{ .string = "user" });

                    var content = std.json.Array.init(allocator);
                    for (msg.content.tool) |part| {
                        var tool_result = std.json.ObjectMap.empty;
                        try tool_result.put(allocator, "toolUseId", .{ .string = part.tool_call_id });

                        const output_text = switch (part.output) {
                            .text => |t| t.value,
                            .json => |j| try j.value.stringify(allocator),
                            .error_text => |e| e.value,
                            .error_json => |e| try e.value.stringify(allocator),
                            .execution_denied => |d| d.reason orelse "Execution denied",
                            .content => "Content output not yet supported",
                        };

                        var result_content = std.json.Array.init(allocator);
                        var text_obj = std.json.ObjectMap.empty;
                        try text_obj.put(allocator, "text", .{ .string = output_text });
                        try result_content.append(.{ .object = text_obj });
                        try tool_result.put(allocator, "content", .{ .array = result_content });

                        // Check for error
                        switch (part.output) {
                            .error_text, .error_json, .execution_denied => {
                                try tool_result.put(allocator, "status", .{ .string = "error" });
                            },
                            else => {},
                        }

                        var wrapper = std.json.ObjectMap.empty;
                        try wrapper.put(allocator, "toolResult", .{ .object = tool_result });
                        try content.append(.{ .object = wrapper });
                    }

                    try message.put(allocator, "content", .{ .array = content });
                    try messages.append(.{ .object = message });
                },
            }
        }

        try body.put(allocator, "messages", .{ .array = messages });

        // Add system prompt
        if (system_content) |sys| {
            var system_array = std.json.Array.init(allocator);
            var sys_obj = std.json.ObjectMap.empty;
            try sys_obj.put(allocator, "text", .{ .string = sys });
            try system_array.append(.{ .object = sys_obj });
            try body.put(allocator, "system", .{ .array = system_array });
        }

        // Add inference config
        var inference_config = std.json.ObjectMap.empty;

        if (call_options.max_output_tokens) |max_tokens| {
            try inference_config.put(allocator, "maxTokens", .{ .integer = try provider_utils.safeCast(i64, max_tokens) });
        }
        if (call_options.temperature) |temp| {
            try inference_config.put(allocator, "temperature", .{ .float = temp });
        }
        if (call_options.top_p) |top_p| {
            try inference_config.put(allocator, "topP", .{ .float = top_p });
        }
        if (call_options.stop_sequences) |stops| {
            var stops_array = std.json.Array.init(allocator);
            for (stops) |stop| {
                try stops_array.append(.{ .string = stop });
            }
            try inference_config.put(allocator, "stopSequences", .{ .array = stops_array });
        }

        if (inference_config.count() > 0) {
            try body.put(allocator, "inferenceConfig", .{ .object = inference_config });
        }

        // Add tools if present
        if (call_options.tools) |tools| {
            var tool_config = std.json.ObjectMap.empty;
            var tools_array = std.json.Array.init(allocator);

            for (tools) |tool| {
                switch (tool) {
                    .function => |func| {
                        var tool_spec = std.json.ObjectMap.empty;
                        try tool_spec.put(allocator, "name", .{ .string = func.name });
                        if (func.description) |desc| {
                            try tool_spec.put(allocator, "description", .{ .string = desc });
                        }
                        try tool_spec.put(allocator, "inputSchema", try func.input_schema.toStdJson(allocator));

                        var tool_obj = std.json.ObjectMap.empty;
                        try tool_obj.put(allocator, "toolSpec", .{ .object = tool_spec });
                        try tools_array.append(.{ .object = tool_obj });
                    },
                    else => {},
                }
            }

            try tool_config.put(allocator, "tools", .{ .array = tools_array });
            try body.put(allocator, "toolConfig", .{ .object = tool_config });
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

    fn getSupportedUrlsVtable(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
    }

    fn doGenerateVtable(
        _: *anyopaque,
        _: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        callback(ctx, .{ .failure = error.UnsupportedGeneration });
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
};

test "BedrockChatLanguageModel init" {
    const allocator = std.testing.allocator;

    var model = BedrockChatLanguageModel.init(
        allocator,
        "anthropic.claude-3-5-sonnet-20241022-v2:0",
        .{ .base_url = "https://bedrock-runtime.us-east-1.amazonaws.com" },
    );

    try std.testing.expectEqualStrings("anthropic.claude-3-5-sonnet-20241022-v2:0", model.getModelId());
    try std.testing.expectEqualStrings("bedrock", model.getProvider());
}

test "Bedrock builds image content from V3 file data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var model = BedrockChatLanguageModel.init(allocator, "chat", .{ .base_url = "https://example.invalid", .region = "us-east-1" });
    const body = try model.buildRequestBody(allocator, .{
        .prompt = &.{.{ .role = .user, .content = .{ .user = &.{
            .{ .file = .{ .media_type = "image/gif", .data = .{ .binary = "abc" } } },
        } } }},
    });
    const message = body.object.get("messages").?.array.items[0].object;
    const image = message.get("content").?.array.items[0].object.get("image").?.object;
    try std.testing.expectEqualStrings("gif", image.get("format").?.string);
    try std.testing.expectEqualStrings("YWJj", image.get("source").?.object.get("bytes").?.string);
}
