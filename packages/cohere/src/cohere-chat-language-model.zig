const std = @import("std");
const lm = @import("provider").language_model;
const provider_utils = @import("provider-utils");

const config_mod = @import("cohere-config.zig");
const options_mod = @import("cohere-options.zig");
const map_finish = @import("map-cohere-finish-reason.zig");

/// Cohere Chat Language Model
pub const CohereChatLanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.CohereConfig,

    /// Create a new Cohere chat language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.CohereConfig,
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

    /// Generation transport is unavailable. Report failure instead of empty content.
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

    /// Build the request body for the chat API
    fn buildRequestBody(
        self: *Self,
        allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !std.json.Value {
        var body = std.json.ObjectMap.empty;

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
                                try func.put(allocator, "arguments", .{ .string = tc.input });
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
            try body.put(allocator, "p", .{ .float = top_p });
        }
        if (call_options.top_k) |top_k| {
            try body.put(allocator, "k", .{ .integer = try provider_utils.safeCast(i64, top_k) });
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
            try body.put(allocator, "stop_sequences", .{ .array = stops_array });
        }

        // Add tools if present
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
                        try func_obj.put(allocator, "parameters", func.input_schema);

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

test "CohereChatLanguageModel init" {
    const allocator = std.testing.allocator;

    var model = CohereChatLanguageModel.init(
        allocator,
        "command-r-plus",
        .{ .base_url = "https://api.cohere.com/v2" },
    );

    try std.testing.expectEqualStrings("command-r-plus", model.getModelId());
    try std.testing.expectEqualStrings("cohere", model.getProvider());
}

test "Cohere chat reports unsupported generation and streaming without fabricated completions" {
    const Probe = struct {
        errors: usize = 0,
        last: ?anyerror = null,

        fn concrete(result: ?lm.LanguageModelV3.GenerateResult, err: ?anyerror, ctx: ?*anyopaque) void {
            if (result != null) @panic("unexpected generated content");
            fail(ctx, err.?);
        }
        fn generate(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
            switch (result) {
                .failure => |err| fail(ctx, err),
                .success => @panic("unexpected generated content"),
            }
        }
        fn fail(ctx: ?*anyopaque, err: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.errors += 1;
            self.last = err;
        }
        fn part(_: ?*anyopaque, _: lm.LanguageModelV3StreamPart) void {
            @panic("unexpected stream part");
        }
        fn complete(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
            @panic("unexpected completion");
        }
    };
    var mock = provider_utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    var chat = CohereChatLanguageModel.init(std.testing.allocator, "chat", .{ .http_client = mock.asInterface() });
    const model = chat.asLanguageModel();
    var probe: Probe = .{};
    chat.doGenerate(.{ .prompt = &.{} }, std.testing.allocator, Probe.concrete, &probe);
    try std.testing.expectEqual(error.UnsupportedGeneration, probe.last.?);
    probe = .{};
    model.doGenerate(.{ .prompt = &.{} }, std.testing.allocator, Probe.generate, &probe);
    try std.testing.expectEqual(error.UnsupportedGeneration, probe.last.?);
    model.doStream(.{ .prompt = &.{} }, std.testing.allocator, .{
        .ctx = &probe,
        .on_part = Probe.part,
        .on_error = Probe.fail,
        .on_complete = Probe.complete,
    });
    try std.testing.expectEqual(error.UnsupportedStreaming, probe.last.?);
    try std.testing.expectEqual(2, probe.errors);
    try std.testing.expectEqual(0, mock.requestCount());
}
