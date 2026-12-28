const std = @import("std");
const lm = @import("provider").language_model;
const postJson = @import("transport.zig").postJson;
const provider_utils = @import("provider-utils");

const config_mod = @import("openai-compatible-config.zig");

/// OpenAI-compatible Chat Language Model
/// Can be used by providers that follow the OpenAI API format
pub const OpenAICompatibleChatLanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.OpenAICompatibleConfig,

    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.OpenAICompatibleConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
            .config = config,
        };
    }

    pub fn getModelId(self: *const Self) []const u8 {
        return self.model_id;
    }

    pub fn getProvider(self: *const Self) []const u8 {
        return self.config.provider;
    }

    pub fn doGenerate(
        self: *Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const result = self.generate(call_options, result_allocator) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        callback(callback_context, .{ .success = result });
    }

    fn generate(self: *Self, options: lm.LanguageModelV3CallOptions, allocator: std.mem.Allocator) !lm.LanguageModelV3.GenerateSuccess {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const ToolCall = struct { id: []const u8, function: struct { name: []const u8, arguments: []const u8 } };
        const Response = struct {
            id: ?[]const u8 = null,
            model: ?[]const u8 = null,
            choices: []const struct {
                finish_reason: ?[]const u8 = null,
                message: struct {
                    content: ?[]const u8 = null,
                    tool_calls: ?[]const ToolCall = null,
                },
            },
            usage: ?struct { prompt_tokens: ?u64 = null, completion_tokens: ?u64 = null } = null,
        };
        const url = try config_mod.buildChatCompletionsUrl(scratch, self.config.base_url);
        const body = try self.buildRequestBody(scratch, options);
        const response = try postJson(Response, scratch, &self.config, url, body, options.headers, options.error_diagnostic);
        if (response.choices.len == 0) return error.InvalidResponse;
        const choice = response.choices[0];
        const calls = choice.message.tool_calls orelse &.{};
        const text = choice.message.content;
        const count = calls.len + @as(usize, @intFromBool(text != null));
        if (count == 0) return error.InvalidResponse;

        const content = try allocator.alloc(lm.LanguageModelV3Content, count);
        var filled: usize = 0;
        errdefer {
            for (content[0..filled]) |*part| part.deinit(allocator);
            allocator.free(content);
        }
        if (text) |value| {
            content[filled] = .{ .text = .{ .text = try allocator.dupe(u8, value) } };
            filled += 1;
        }
        for (calls) |call| {
            const id = try allocator.dupe(u8, call.id);
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, call.function.name);
            errdefer allocator.free(name);
            content[filled] = .{ .tool_call = .{
                .tool_call_id = id,
                .tool_name = name,
                .input = try allocator.dupe(u8, call.function.arguments),
            } };
            filled += 1;
        }

        const id = if (response.id) |s| try allocator.dupe(u8, s) else null;
        errdefer if (id) |s| allocator.free(s);
        const model = if (response.model) |s| try allocator.dupe(u8, s) else null;
        const finish = choice.finish_reason orelse "";
        return .{
            .content = content,
            .finish_reason = if (std.mem.eql(u8, finish, "tool_calls"))
                .tool_calls
            else if (std.mem.eql(u8, finish, "content_filter"))
                .content_filter
            else
                lm.LanguageModelV3FinishReason.fromString(finish),
            .usage = if (response.usage) |u| lm.LanguageModelV3Usage.initWithTotals(u.prompt_tokens, u.completion_tokens) else lm.LanguageModelV3Usage.init(),
            .response = .{ .metadata = .{ .id = id, .model_id = model } },
        };
    }

    /// This adapter does not yet decode server-sent events.
    pub fn doStream(
        _: *Self,
        _: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        callbacks.on_error(callbacks.ctx, error.UnsupportedStreaming);
    }

    fn buildRequestBody(
        self: *Self,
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
                            .file => return error.UnsupportedFileType,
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
                                // Stringify the JsonValue input
                                const input_str = try tc.input.stringify(allocator);
                                try func.put(allocator, "arguments", .{ .string = input_str });
                                try tool_call.put(allocator, "function", .{ .object = func });

                                try tool_calls.append(.{ .object = tool_call });
                            },
                            .file => return error.UnsupportedFileType,
                            .tool_result => return error.UnsupportedToolResultContent,
                            .reasoning => {},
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
                            .content => |items| blk: {
                                var text = std.ArrayList(u8).empty;
                                for (items) |item| switch (item) {
                                    .text => |part_text| try text.appendSlice(allocator, part_text.text),
                                    else => return error.UnsupportedToolResultContent,
                                };
                                break :blk text.items;
                            },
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
        if (call_options.seed) |seed| {
            try body.put(allocator, "seed", .{ .integer = try provider_utils.safeCast(i64, seed) });
        }
        if (call_options.frequency_penalty) |penalty| {
            try body.put(allocator, "frequency_penalty", .{ .float = penalty });
        }
        if (call_options.presence_penalty) |penalty| {
            try body.put(allocator, "presence_penalty", .{ .float = penalty });
        }

        if (call_options.stop_sequences) |stops| {
            var stops_array = std.json.Array.init(allocator);
            for (stops) |stop| {
                try stops_array.append(.{ .string = stop });
            }
            try body.put(allocator, "stop", .{ .array = stops_array });
        }

        switch (call_options.response_format) {
            .text => {},
            .json => |json| {
                var format = std.json.ObjectMap.empty;
                if (json.schema) |schema| {
                    var definition = std.json.ObjectMap.empty;
                    try definition.put(allocator, "name", .{ .string = json.name orelse "response" });
                    if (json.description) |description| try definition.put(allocator, "description", .{ .string = description });
                    try definition.put(allocator, "schema", try schema.toStdJson(allocator));
                    try definition.put(allocator, "strict", .{ .bool = false });
                    try format.put(allocator, "type", .{ .string = "json_schema" });
                    try format.put(allocator, "json_schema", .{ .object = definition });
                } else {
                    try format.put(allocator, "type", .{ .string = "json_object" });
                }
                try body.put(allocator, "response_format", .{ .object = format });
            },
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
                        // Convert JsonValue to std.json.Value
                        const params_std_json = try func.input_schema.toStdJson(allocator);
                        try func_obj.put(allocator, "parameters", params_std_json);

                        try tool_obj.put(allocator, "function", .{ .object = func_obj });
                        try tools_array.append(.{ .object = tool_obj });
                    },
                    else => {},
                }
            }
            try body.put(allocator, "tools", .{ .array = tools_array });
            if (call_options.tool_choice) |choice| {
                switch (choice) {
                    .auto, .none, .required => try body.put(allocator, "tool_choice", .{ .string = choice.getType() }),
                    .tool => |tool| {
                        var function = std.json.ObjectMap.empty;
                        try function.put(allocator, "name", .{ .string = tool.tool_name });
                        var selected = std.json.ObjectMap.empty;
                        try selected.put(allocator, "type", .{ .string = "function" });
                        try selected.put(allocator, "function", .{ .object = function });
                        try body.put(allocator, "tool_choice", .{ .object = selected });
                    },
                }
            }
        }

        return .{ .object = body };
    }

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

    fn getSupportedUrlsVtable(
        impl: *anyopaque,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        _ = impl;
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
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

test "OpenAICompatibleChatLanguageModel init" {
    const allocator = std.testing.allocator;

    var model = OpenAICompatibleChatLanguageModel.init(
        allocator,
        "test-model",
        .{ .base_url = "https://api.example.com/v1" },
    );

    try std.testing.expectEqualStrings("test-model", model.getModelId());
}
