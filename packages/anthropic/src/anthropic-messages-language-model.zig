const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");
const json_value = @import("provider").json_value;

const api = @import("anthropic-messages-api.zig");
const options_mod = @import("anthropic-messages-options.zig");
const convert = @import("convert-to-anthropic-messages-prompt.zig");
const prepare_tools = @import("anthropic-prepare-tools.zig");
const map_stop = @import("map-anthropic-stop-reason.zig");
const config_mod = @import("anthropic-config.zig");
const error_mod = @import("anthropic-error.zig");

/// Anthropic Messages Language Model implementation
pub const AnthropicMessagesLanguageModel = struct {
    const Self = @This();

    /// Model ID
    model_id: []const u8,

    /// Configuration
    config: config_mod.AnthropicConfig,

    /// Allocator for internal operations
    allocator: std.mem.Allocator,

    pub const specification_version = "v3";

    /// Initialize a new Anthropic messages language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.AnthropicConfig,
    ) Self {
        return .{
            .model_id = model_id,
            .config = config,
            .allocator = allocator,
        };
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        return self.config.provider;
    }

    /// Get the model ID
    pub fn getModelId(self: *const Self) []const u8 {
        return self.model_id;
    }

    /// Generate a response (non-streaming)
    pub fn doGenerate(
        self: *const Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        context: ?*anyopaque,
    ) void {
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        const result = self.doGenerateInternal(request_allocator, result_allocator, call_options) catch |err| {
            callback(context, .{ .failure = err });
            return;
        };

        callback(context, .{ .success = result });
    }

    const PreparedCall = struct {
        http_client: provider_utils.HttpClient,
        url: []const u8,
        headers: std.StringHashMap([]const u8),
        body: []const u8,
        warnings: []const shared.SharedV3Warning,
    };

    /// Build the HTTP request for a call. Everything is allocated from the request arena.
    fn prepareCall(
        self: *const Self,
        request_allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
        stream: bool,
    ) !PreparedCall {
        var all_warnings = std.ArrayList(shared.SharedV3Warning).empty;
        var all_betas = std.StringHashMap(void).init(request_allocator);

        // Check for unsupported features
        if (call_options.frequency_penalty != null) {
            try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("frequencyPenalty", null));
        }

        if (call_options.presence_penalty != null) {
            try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("presencePenalty", null));
        }

        if (call_options.seed != null) {
            try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("seed", null));
        }

        // Clamp temperature
        var temperature = call_options.temperature;
        if (temperature) |t| {
            if (t > 1.0) {
                temperature = 1.0;
                try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("temperature", "Temperature exceeds anthropic maximum of 1.0, clamped to 1.0"));
            } else if (t < 0.0) {
                temperature = 0.0;
                try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("temperature", "Temperature below anthropic minimum of 0, clamped to 0"));
            }
        }

        // Get model capabilities
        const capabilities = options_mod.getModelCapabilities(self.model_id);

        // Determine max tokens
        const max_tokens = call_options.max_output_tokens orelse capabilities.max_output_tokens;

        // Convert messages
        var convert_result = try convert.convertToAnthropicMessagesPrompt(request_allocator, .{
            .prompt = call_options.prompt,
            .send_reasoning = true,
        });
        try all_warnings.appendSlice(request_allocator, convert_result.warnings);

        // Merge betas from message conversion
        var beta_iter = convert_result.betas.iterator();
        while (beta_iter.next()) |entry| {
            try all_betas.put(entry.key_ptr.*, {});
        }

        // Prepare tools
        var tools_result = try prepare_tools.prepareTools(request_allocator, .{
            .tools = call_options.tools,
            .tool_choice = call_options.tool_choice,
        });
        try all_warnings.appendSlice(request_allocator, tools_result.tool_warnings);

        // Merge betas from tools
        var tools_beta_iter = tools_result.betas.iterator();
        while (tools_beta_iter.next()) |entry| {
            try all_betas.put(entry.key_ptr.*, {});
        }

        // Build request body
        const request = api.AnthropicMessagesRequest{
            .model = self.model_id,
            .messages = convert_result.messages,
            .max_tokens = max_tokens,
            .system = convert_result.system,
            .temperature = temperature,
            .top_p = call_options.top_p,
            .top_k = call_options.top_k,
            .stop_sequences = call_options.stop_sequences,
            .tools = tools_result.tools,
            // The API rejects a tool choice without tools
            .tool_choice = if (tools_result.tools != null) tools_result.tool_choice else null,
            .stream = stream,
        };

        // Build URL
        const url = try self.config.buildUrl(request_allocator, "/messages", self.model_id);

        // Get headers. Beta flags add up instead of replacing each other, since
        // the converted prompt and tools rely on theirs.
        var headers = try self.config.getHeaders(request_allocator);
        try collectBetas(&all_betas, headers);
        if (call_options.headers) |user_headers| {
            try collectBetas(&all_betas, user_headers);
            try provider_utils.mergeHeaders(&headers, user_headers);
        }

        // Add beta header if needed
        if (all_betas.count() > 0) {
            var beta_list = std.ArrayList(u8).empty;
            var iter = all_betas.keyIterator();
            while (iter.next()) |beta| {
                if (beta_list.items.len > 0) try beta_list.append(request_allocator, ',');
                try beta_list.appendSlice(request_allocator, beta.*);
            }
            var beta_header = std.StringHashMap([]const u8).init(request_allocator);
            try beta_header.put("anthropic-beta", beta_list.items);
            try provider_utils.mergeHeaders(&headers, beta_header);
        }

        return .{
            .http_client = self.config.http_client orelse return error.NoHttpClient,
            .url = url,
            .headers = headers,
            .body = try serializeRequest(request_allocator, request),
            .warnings = all_warnings.items,
        };
    }

    /// Add the flags of an `anthropic-beta` header, whichever case its name uses
    fn collectBetas(betas: *std.StringHashMap(void), headers: std.StringHashMap([]const u8)) !void {
        var iter = headers.iterator();
        while (iter.next()) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, "anthropic-beta")) continue;
            var flags = std.mem.tokenizeAny(u8, entry.value_ptr.*, ", ");
            while (flags.next()) |flag| try betas.put(flag, {});
        }
    }

    fn doGenerateInternal(
        self: *const Self,
        request_allocator: std.mem.Allocator,
        result_allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !GenerateResultOk {
        const call = try self.prepareCall(request_allocator, call_options, false);
        const response_body = try provider_utils.postForBody(
            call.http_client,
            call.url,
            call.headers,
            call.body,
            request_allocator,
            self.config.provider,
            call_options.error_diagnostic,
        );
        const response = std.json.parseFromSliceLeaky(Message, result_allocator, response_body, parse_options) catch |err| {
            return if (err == error.OutOfMemory) err else error.InvalidResponse;
        };

        var content = std.ArrayList(lm.LanguageModelV3Content).empty;
        for (response.content) |block| {
            switch (block.kind() orelse continue) {
                .text => try content.append(result_allocator, .{ .text = .{ .text = block.text } }),
                .thinking => try content.append(result_allocator, .{ .reasoning = .{ .text = block.thinking } }),
                .redacted_thinking => try content.append(result_allocator, .{ .reasoning = .{ .text = "" } }),
                .tool_use, .server_tool_use => |kind| try content.append(result_allocator, .{
                    .tool_call = .{
                        .tool_call_id = block.id,
                        .tool_name = block.name,
                        .input = if (block.input == .null) "{}" else try std.json.Stringify.valueAlloc(result_allocator, block.input, .{}),
                        // Anthropic runs server tools itself
                        .provider_executed = kind == .server_tool_use,
                    },
                }),
            }
        }

        return .{
            .content = try content.toOwnedSlice(result_allocator),
            .finish_reason = map_stop.mapAnthropicStopReason(response.stop_reason, false),
            .usage = if (response.usage) |usage| api.convertAnthropicMessagesUsage(usage) else lm.LanguageModelV3Usage.init(),
            .warnings = try shared.SharedV3Warning.cloneSlice(result_allocator, call.warnings),
            .response_id = if (response.id.len > 0) response.id else null,
            .model_id = if (response.model.len > 0) response.model else null,
        };
    }

    /// Stream a response
    pub fn doStream(
        self: *const Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        self.doStreamInternal(request_allocator, result_allocator, call_options, callbacks) catch |err| {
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
        const call = try self.prepareCall(request_allocator, call_options, true);
        callbacks.on_part(callbacks.ctx, .{ .stream_start = .{
            .warnings = try shared.SharedV3Warning.cloneSlice(result_allocator, call.warnings),
        } });

        var state = StreamState{
            .callbacks = callbacks,
            .result_allocator = result_allocator,
            .content_blocks = std.AutoHashMap(u32, ContentBlockState).init(request_allocator),
        };
        try provider_utils.postEventStream(call.http_client, request_allocator, .{
            .url = call.url,
            .headers = call.headers,
            .body = call.body,
            .provider = self.config.provider,
            .diagnostic = call_options.error_diagnostic,
        }, StreamState.onEvent, &state);
        if (state.failure) |err| return err;
        state.finish();
    }

    /// Convert to LanguageModelV3 interface
    pub fn asLanguageModel(self: *Self) lm.LanguageModelV3 {
        return .{
            .vtable = &vtable,
            .impl = self,
        };
    }

    const vtable = lm.LanguageModelV3.VTable{
        .getProvider = getProviderVtable,
        .getModelId = getModelIdVtable,
        .getSupportedUrls = getSupportedUrlsVtable,
        .doGenerate = doGenerateVtable,
        .doStream = doStreamVtable,
    };

    fn getProviderVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getProvider();
    }

    fn getModelIdVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getModelId();
    }

    fn getSupportedUrlsVtable(
        impl: *anyopaque,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        context: ?*anyopaque,
    ) void {
        _ = impl;
        // Anthropic doesn't support URL-based file inputs
        const empty_map = std.StringHashMap([]const []const u8).init(allocator);
        callback(context, .{ .success = empty_map });
    }

    fn doGenerateVtable(
        impl: *anyopaque,
        options: lm.LanguageModelV3CallOptions,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const result = self.doGenerateInternal(arena.allocator(), allocator, options) catch |err| {
            callback(context, .{ .failure = err });
            return;
        };
        callback(context, .{ .success = .{
            .content = result.content,
            .finish_reason = result.finish_reason,
            .usage = result.usage,
            .warnings = result.warnings,
            .response = .{ .metadata = .{ .id = result.response_id, .model_id = result.model_id } },
        } });
    }

    fn doStreamVtable(
        impl: *anyopaque,
        options: lm.LanguageModelV3CallOptions,
        allocator: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.doStream(options, allocator, callbacks);
    }
};

/// Result of generate call
pub const GenerateResult = union(enum) {
    ok: GenerateResultOk,
    err: anyerror,
};

pub const GenerateResultOk = struct {
    content: []lm.LanguageModelV3Content,
    finish_reason: lm.LanguageModelV3FinishReason,
    usage: lm.LanguageModelV3Usage,
    warnings: []shared.SharedV3Warning,
    response_id: ?[]const u8 = null,
    model_id: ?[]const u8 = null,
};

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

const Usage = @FieldType(api.AnthropicMessagesResponse, "usage");

const Message = struct {
    id: []const u8 = "",
    model: []const u8 = "",
    content: []const ContentBlock = &.{},
    stop_reason: ?[]const u8 = null,
    usage: ?Usage = null,
};

/// The fields of every content block kind, told apart by `type`
const ContentBlock = struct {
    type: []const u8,
    id: []const u8 = "",
    name: []const u8 = "",
    text: []const u8 = "",
    thinking: []const u8 = "",
    input: std.json.Value = .null,

    const Kind = enum {
        text,
        thinking,
        redacted_thinking,
        tool_use,
        server_tool_use,

        fn isTool(self: Kind) bool {
            return self == .tool_use or self == .server_tool_use;
        }
    };

    fn kind(self: ContentBlock) ?Kind {
        return std.meta.stringToEnum(Kind, self.type);
    }
};

const StreamEvent = struct {
    type: []const u8,
    index: u32 = 0,
    message: ?Message = null,
    content_block: ?ContentBlock = null,
    delta: ?struct {
        type: []const u8 = "",
        text: []const u8 = "",
        thinking: []const u8 = "",
        partial_json: []const u8 = "",
        stop_reason: ?[]const u8 = null,
    } = null,
    usage: ?struct { output_tokens: ?u64 = null } = null,
    @"error": ?struct { message: []const u8 = "" } = null,
};

/// State for tracking a content block during streaming
const ContentBlockState = struct {
    id: []const u8,
    kind: ContentBlock.Kind,
    tool_name: []const u8 = "",
    input: std.ArrayList(u8) = .empty,
};

/// State for stream processing
const StreamState = struct {
    callbacks: lm.LanguageModelV3.StreamCallbacks,
    /// Allocates what the emitted parts refer to
    result_allocator: std.mem.Allocator,
    content_blocks: std.AutoHashMap(u32, ContentBlockState),
    finish_reason: lm.LanguageModelV3FinishReason = .unknown,
    usage: ?Usage = null,
    failure: ?anyerror = null,

    fn onEvent(ctx: ?*anyopaque, event: provider_utils.EventSourceParser.Event) void {
        const self: *StreamState = @ptrCast(@alignCast(ctx.?));
        if (self.failure != null) return;
        self.processEvent(event.data) catch |err| {
            self.failure = err;
        };
    }

    fn emit(self: *StreamState, part: lm.LanguageModelV3StreamPart) void {
        self.callbacks.on_part(self.callbacks.ctx, part);
    }

    fn processEvent(self: *StreamState, data: []const u8) !void {
        const event = std.json.parseFromSliceLeaky(StreamEvent, self.result_allocator, data, parse_options) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.emit(.{ .@"error" = .{ .err = err, .message = "Failed to parse SSE chunk JSON" } });
            return;
        };
        const Kind = enum { message_start, content_block_start, content_block_delta, content_block_stop, message_delta, @"error" };
        switch (std.meta.stringToEnum(Kind, event.type) orelse return) {
            .message_start => {
                const message = event.message orelse return;
                self.usage = message.usage;
                self.emit(.{ .response_metadata = .{ .id = message.id, .model_id = message.model } });
            },
            .content_block_start => try self.startBlock(event.index, event.content_block orelse return),
            .content_block_delta => {
                const block = self.content_blocks.getPtr(event.index) orelse return;
                const delta = event.delta orelse return;
                if (std.mem.eql(u8, delta.type, "text_delta")) {
                    self.emit(.{ .text_delta = .{ .id = block.id, .delta = delta.text } });
                } else if (std.mem.eql(u8, delta.type, "thinking_delta")) {
                    self.emit(.{ .reasoning_delta = .{ .id = block.id, .delta = delta.thinking } });
                } else if (std.mem.eql(u8, delta.type, "input_json_delta") and block.kind.isTool()) {
                    try block.input.appendSlice(self.result_allocator, delta.partial_json);
                    self.emit(.{ .tool_input_delta = .{ .id = block.id, .delta = delta.partial_json } });
                }
            },
            .content_block_stop => {
                const entry = self.content_blocks.fetchRemove(event.index) orelse return;
                const block = entry.value;
                switch (block.kind) {
                    .text => self.emit(.{ .text_end = .{ .id = block.id } }),
                    .thinking => self.emit(.{ .reasoning_end = .{ .id = block.id } }),
                    .tool_use, .server_tool_use => {
                        self.emit(.{ .tool_input_end = .{ .id = block.id } });
                        self.emit(.{
                            .tool_call = .{
                                .tool_call_id = block.id,
                                .tool_name = block.tool_name,
                                .input = if (block.input.items.len > 0) block.input.items else "{}",
                                // Anthropic runs server tools itself
                                .provider_executed = block.kind == .server_tool_use,
                            },
                        });
                    },
                    .redacted_thinking => {},
                }
            },
            .message_delta => {
                if (event.delta) |delta| {
                    if (delta.stop_reason) |reason| self.finish_reason = map_stop.mapAnthropicStopReason(reason, false);
                }
                // The count is cumulative
                if (event.usage) |usage| {
                    if (self.usage) |*total| {
                        if (usage.output_tokens) |count| total.output_tokens = @intCast(count);
                    }
                }
            },
            .@"error" => {
                self.finish_reason = .@"error";
                self.emit(.{ .@"error" = .{ .err = error.ApiError, .message = if (event.@"error") |err| err.message else null } });
            },
        }
    }

    fn startBlock(self: *StreamState, index: u32, block: ContentBlock) !void {
        const kind = block.kind() orelse return;
        const id = if (kind.isTool()) block.id else try std.fmt.allocPrint(self.result_allocator, "{d}", .{index});
        try self.content_blocks.put(index, .{ .id = id, .kind = kind, .tool_name = block.name });
        switch (kind) {
            .text => self.emit(.{ .text_start = .{ .id = id } }),
            .thinking => self.emit(.{ .reasoning_start = .{ .id = id } }),
            .tool_use, .server_tool_use => self.emit(.{ .tool_input_start = .{
                .id = id,
                .tool_name = block.name,
                .provider_executed = kind == .server_tool_use,
            } }),
            .redacted_thinking => {},
        }
    }

    fn finish(self: *StreamState) void {
        self.emit(.{ .finish = .{
            .finish_reason = self.finish_reason,
            .usage = if (self.usage) |usage| api.convertAnthropicMessagesUsage(usage) else lm.LanguageModelV3Usage.init(),
        } });
        self.callbacks.on_complete(self.callbacks.ctx, null);
    }
};

/// Serialize request to JSON
fn serializeRequest(allocator: std.mem.Allocator, request: api.AnthropicMessagesRequest) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(request, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

test "AnthropicMessagesLanguageModel basic" {
    const allocator = std.testing.allocator;

    const config = config_mod.AnthropicConfig{
        .provider = "anthropic.messages",
        .base_url = "https://api.anthropic.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.AnthropicConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
    };

    const model = AnthropicMessagesLanguageModel.init(allocator, "claude-sonnet-4-5", config);
    try std.testing.expectEqualStrings("anthropic.messages", model.getProvider());
    try std.testing.expectEqualStrings("claude-sonnet-4-5", model.getModelId());
}

test "Anthropic API version constant" {
    try std.testing.expectEqualStrings("2023-06-01", config_mod.anthropic_version);
}

test "Anthropic stop reason mapping" {
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.stop, map_stop.mapAnthropicStopReason("end_turn", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.stop, map_stop.mapAnthropicStopReason("pause_turn", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.tool_calls, map_stop.mapAnthropicStopReason("tool_use", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.stop, map_stop.mapAnthropicStopReason("tool_use", true));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.length, map_stop.mapAnthropicStopReason("max_tokens", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.content_filter, map_stop.mapAnthropicStopReason("refusal", false));
}

test "Anthropic usage conversion" {
    const usage = api.AnthropicMessagesResponse.Usage{
        .input_tokens = 100,
        .output_tokens = 50,
        .cache_creation_input_tokens = 10,
        .cache_read_input_tokens = 5,
    };

    const converted = api.convertAnthropicMessagesUsage(usage);
    try std.testing.expectEqual(@as(u64, 100), converted.input_tokens.total.?);
    try std.testing.expectEqual(@as(u64, 50), converted.output_tokens.total.?);
}

test "Anthropic config buildUrl" {
    const allocator = std.testing.allocator;

    const config = config_mod.AnthropicConfig{
        .provider = "anthropic.messages",
        .base_url = "https://api.anthropic.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.AnthropicConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
    };

    const url = try config.buildUrl(allocator, "/messages", "claude-sonnet-4-5");
    defer allocator.free(url);

    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", url);
}
