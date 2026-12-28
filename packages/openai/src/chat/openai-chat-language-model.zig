const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");
const transport = @import("../response-capture.zig");
const json_value = @import("provider").json_value;

const api = @import("openai-chat-api.zig");
const options_mod = @import("openai-chat-options.zig");
const convert = @import("convert-to-openai-chat-messages.zig");
const prepare_tools = @import("openai-chat-prepare-tools.zig");
const map_finish = @import("map-openai-finish-reason.zig");
const config_mod = @import("../openai-config.zig");
const error_mod = @import("../openai-error.zig");

/// OpenAI Chat Language Model implementation
pub const OpenAIChatLanguageModel = struct {
    const Self = @This();

    /// Model ID
    model_id: []const u8,

    /// Configuration
    config: config_mod.OpenAIConfig,

    /// Allocator for internal operations
    allocator: std.mem.Allocator,

    pub const specification_version = "v3";

    /// Initialize a new OpenAI chat language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.OpenAIConfig,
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
        callback: *const fn (?*anyopaque, GenerateResult) void,
        context: ?*anyopaque,
    ) void {
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        // Build the result
        const result = self.doGenerateInternal(request_allocator, result_allocator, call_options) catch |err| {
            callback(context, .{ .err = err });
            return;
        };

        callback(context, .{ .ok = result });
    }

    fn doGenerateInternal(
        self: *const Self,
        request_allocator: std.mem.Allocator,
        result_allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !GenerateResultOk {
        const call = try self.prepareCall(request_allocator, call_options, false);
        const response_body = try transport.post(
            call.http_client,
            call.url,
            call.headers,
            call.body,
            request_allocator,
            self.config.provider,
            call_options.error_diagnostic,
        );

        // Parse response
        const parsed = std.json.parseFromSlice(api.OpenAIChatResponse, request_allocator, response_body, .{ .ignore_unknown_fields = true }) catch {
            return error.InvalidResponse;
        };
        const response = parsed.value;

        const message = if (response.choices.len > 0) response.choices[0].message else api.OpenAIChatResponse.Message{ .role = "assistant" };
        const text = message.content orelse "";
        const calls = message.tool_calls orelse &.{};
        const annotations = message.annotations orelse &.{};
        const count = @as(usize, @intFromBool(text.len != 0)) + calls.len + annotations.len;
        const content = try result_allocator.alloc(lm.LanguageModelV3Content, count);
        var filled: usize = 0;
        errdefer {
            for (content[0..filled]) |*part| part.deinit(result_allocator);
            result_allocator.free(content);
        }

        if (text.len != 0) {
            content[filled] = .{ .text = .{ .text = try result_allocator.dupe(u8, text) } };
            filled += 1;
        }
        for (calls) |tc| {
            const call_id = tc.id orelse return error.InvalidResponse;
            if (call_id.len == 0) return error.InvalidResponse;
            const id = try result_allocator.dupe(u8, call_id);
            errdefer result_allocator.free(id);
            const name = try result_allocator.dupe(u8, tc.function.name);
            errdefer result_allocator.free(name);
            content[filled] = .{ .tool_call = .{
                .tool_call_id = id,
                .tool_name = name,
                .input = try result_allocator.dupe(u8, tc.function.arguments orelse "{}"),
            } };
            filled += 1;
        }
        for (annotations) |ann| {
            const id = try provider_utils.generateId(result_allocator);
            errdefer result_allocator.free(id);
            const url = try result_allocator.dupe(u8, ann.url_citation.url);
            errdefer result_allocator.free(url);
            const title = if (ann.url_citation.title) |t| try result_allocator.dupe(u8, t) else null;
            content[filled] = .{ .source = lm.LanguageModelV3Source.initUrl(id, url, title) };
            filled += 1;
        }

        const response_id = if (response.id.len > 0) try result_allocator.dupe(u8, response.id) else null;
        errdefer if (response_id) |id| result_allocator.free(id);
        const model_id = if (response.model.len > 0) try result_allocator.dupe(u8, response.model) else null;
        errdefer if (model_id) |id| result_allocator.free(id);

        // Convert usage
        const usage = api.convertOpenAIChatUsage(response.usage);

        // Get finish reason
        const finish_reason = if (response.choices.len > 0)
            map_finish.mapOpenAIFinishReason(response.choices[0].finish_reason)
        else
            .unknown;

        return .{
            .content = content,
            .finish_reason = finish_reason,
            .usage = usage,
            .warnings = try shared.SharedV3Warning.cloneSlice(result_allocator, call.warnings),
            .response_id = response_id,
            .model_id = model_id,
        };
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

        // Check for unsupported features
        if (call_options.top_k != null) {
            try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("topK", null));
        }

        // Determine system message mode
        const is_reasoning = options_mod.isReasoningModel(self.model_id);
        const system_mode: convert.ConvertOptions.SystemMessageMode = if (is_reasoning) .developer else .system;

        // Convert messages
        const convert_result = try convert.convertToOpenAIChatMessages(request_allocator, .{
            .prompt = call_options.prompt,
            .system_message_mode = system_mode,
        });
        try all_warnings.appendSlice(request_allocator, convert_result.warnings);

        // Prepare tools
        const tools_result = try prepare_tools.prepareChatTools(request_allocator, .{
            .tools = call_options.tools,
            .tool_choice = call_options.tool_choice,
        });
        try all_warnings.appendSlice(request_allocator, tools_result.tool_warnings);

        // Build request body
        var request = api.OpenAIChatRequest{
            .model = self.model_id,
            .messages = convert_result.messages,
            .tools = tools_result.tools,
            .tool_choice = tools_result.tool_choice,
            .max_tokens = call_options.max_output_tokens,
            .temperature = call_options.temperature,
            .top_p = call_options.top_p,
            .frequency_penalty = call_options.frequency_penalty,
            .presence_penalty = call_options.presence_penalty,
            .stop = call_options.stop_sequences,
            .seed = call_options.seed,
            .stream = stream,
            .stream_options = if (stream) .{ .include_usage = true } else null,
        };
        switch (call_options.response_format) {
            .text => {},
            .json => |json| request.response_format = if (json.schema) |schema| .{
                .json_schema = .{
                    .json_schema = .{
                        .schema = schema,
                        // Strict mode rejects schemas outside the subset OpenAI supports
                        .strict = false,
                        .name = json.name orelse "response",
                        .description = json.description,
                    },
                },
            } else .{ .json_object = .{} },
        }

        // Handle reasoning model restrictions
        if (is_reasoning) {
            if (request.temperature != null) {
                request.temperature = null;
                try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("temperature", "temperature is not supported for reasoning models"));
            }
            if (request.top_p != null) {
                request.top_p = null;
                try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("topP", "topP is not supported for reasoning models"));
            }
            if (request.frequency_penalty != null) {
                request.frequency_penalty = null;
                try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("frequencyPenalty", "frequencyPenalty is not supported for reasoning models"));
            }
            if (request.presence_penalty != null) {
                request.presence_penalty = null;
                try all_warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature("presencePenalty", "presencePenalty is not supported for reasoning models"));
            }
            // Use max_completion_tokens for reasoning models
            if (request.max_tokens) |mt| {
                request.max_completion_tokens = mt;
                request.max_tokens = null;
            }
        }

        var headers = try self.config.getHeaders(request_allocator);
        if (call_options.headers) |user_headers| try provider_utils.mergeHeaders(&headers, user_headers);

        return .{
            .http_client = self.config.http_client orelse return error.NoHttpClient,
            .url = try self.config.buildUrl(request_allocator, "/chat/completions", self.model_id),
            .headers = headers,
            .body = try serializeRequest(request_allocator, request),
            .warnings = all_warnings.items,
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

        var stream_state = StreamState{
            .callbacks = callbacks,
            .request_allocator = request_allocator,
            .result_allocator = result_allocator,
        };
        try provider_utils.postEventStream(call.http_client, request_allocator, .{
            .url = call.url,
            .headers = call.headers,
            .body = call.body,
            .provider = self.config.provider,
            .diagnostic = call_options.error_diagnostic,
        }, StreamState.onEvent, &stream_state);
        if (stream_state.failure) |err| return err;
        stream_state.finish();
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

    fn getSupportedUrlsVtable(
        impl: *anyopaque,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        _ = impl;
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
    }

    fn getProviderVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getProvider();
    }

    fn getModelIdVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getModelId();
    }

    fn doGenerateVtable(
        impl: *anyopaque,
        options: lm.LanguageModelV3CallOptions,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        // Wrap callback to convert result type
        const Wrapper = struct {
            fn wrap(ctx: ?*anyopaque, result: GenerateResult) void {
                const cb_data = @as(*const struct { cb: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void, user_ctx: ?*anyopaque }, @ptrCast(@alignCast(ctx)));
                switch (result) {
                    .ok => |ok| {
                        cb_data.cb(cb_data.user_ctx, .{
                            .success = .{
                                .content = ok.content,
                                .finish_reason = ok.finish_reason,
                                .usage = ok.usage,
                                .warnings = ok.warnings,
                                .response = .{ .metadata = .{ .id = ok.response_id, .model_id = ok.model_id } },
                            },
                        });
                    },
                    .err => |err| {
                        cb_data.cb(cb_data.user_ctx, .{ .failure = err });
                    },
                }
            }
        };
        var wrapper_data = struct { cb: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void, user_ctx: ?*anyopaque }{ .cb = callback, .user_ctx = context };
        self.doGenerate(options, allocator, Wrapper.wrap, @ptrCast(&wrapper_data));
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

/// State for tracking tool calls during streaming
const ToolCallState = struct {
    index: u32,
    id: []const u8,
    name: []const u8,
    arguments: std.ArrayList(u8) = .empty,
};

/// State for stream processing
const StreamState = struct {
    callbacks: lm.LanguageModelV3.StreamCallbacks,
    request_allocator: std.mem.Allocator,
    /// Allocates what the emitted parts refer to
    result_allocator: std.mem.Allocator,
    tool_calls: std.ArrayList(ToolCallState) = .empty,
    has_metadata: bool = false,
    is_text_active: bool = false,
    finish_reason: lm.LanguageModelV3FinishReason = .unknown,
    usage: ?lm.LanguageModelV3Usage = null,
    failure: ?anyerror = null,

    fn onEvent(ctx: ?*anyopaque, event: provider_utils.EventSourceParser.Event) void {
        const self: *StreamState = @ptrCast(@alignCast(ctx.?));
        if (self.failure != null) return;
        self.processChunk(event.data) catch |err| {
            self.failure = err;
        };
    }

    fn emit(self: *StreamState, part: lm.LanguageModelV3StreamPart) void {
        self.callbacks.on_part(self.callbacks.ctx, part);
    }

    fn processChunk(self: *StreamState, data: []const u8) !void {
        const chunk = std.json.parseFromSliceLeaky(api.OpenAIChatChunk, self.result_allocator, data, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| {
            if (err == error.OutOfMemory) return err;
            // Report JSON parse error to caller but continue processing subsequent chunks
            self.emit(.{ .@"error" = .{ .err = err, .message = "Failed to parse SSE chunk JSON" } });
            return;
        };

        // Handle error chunks
        if (chunk.@"error") |err| {
            self.finish_reason = .@"error";
            self.emit(.{ .@"error" = .{ .err = error.ApiError, .message = err.message } });
            return;
        }

        if (!self.has_metadata and chunk.id != null) {
            self.has_metadata = true;
            self.emit(.{ .response_metadata = .{ .id = chunk.id, .model_id = chunk.model, .timestamp = chunk.created } });
        }

        // Handle usage
        if (chunk.usage) |usage| {
            self.usage = api.convertOpenAIChatUsage(usage);
        }

        // Process choices
        if (chunk.choices.len == 0) return;
        const choice = chunk.choices[0];
        if (choice.finish_reason) |reason| {
            self.finish_reason = map_finish.mapOpenAIFinishReason(reason);
        }

        if (choice.delta.content) |content| {
            if (content.len > 0) {
                if (!self.is_text_active) {
                    self.is_text_active = true;
                    self.emit(.{ .text_start = .{ .id = "0" } });
                }
                self.emit(.{ .text_delta = .{ .id = "0", .delta = content } });
            }
        }
        for (choice.delta.tool_calls orelse &.{}) |delta| {
            try self.processToolCallDelta(delta);
        }
        for (choice.delta.annotations orelse &.{}) |annotation| {
            self.emit(.{ .source = .{
                .source_type = .url,
                .id = try provider_utils.generateId(self.result_allocator),
                .data = .{ .url = .{
                    .url = annotation.url_citation.url,
                    .title = annotation.url_citation.title,
                } },
            } });
        }
    }

    fn processToolCallDelta(self: *StreamState, delta: api.OpenAIChatChunk.DeltaToolCall) !void {
        const tool_call = for (self.tool_calls.items) |*known| {
            if (known.index == delta.index) break known;
        } else blk: {
            // The first delta of a call carries its ID and name
            const function = delta.function orelse return error.InvalidResponse;
            const started = ToolCallState{
                .index = delta.index,
                .id = delta.id orelse return error.InvalidResponse,
                .name = function.name orelse return error.InvalidResponse,
            };
            try self.tool_calls.append(self.request_allocator, started);
            self.emit(.{ .tool_input_start = .{ .id = started.id, .tool_name = started.name } });
            break :blk &self.tool_calls.items[self.tool_calls.items.len - 1];
        };

        const function = delta.function orelse return;
        const arguments = function.arguments orelse return;
        if (arguments.len == 0) return;
        try tool_call.arguments.appendSlice(self.result_allocator, arguments);
        self.emit(.{ .tool_input_delta = .{ .id = tool_call.id, .delta = arguments } });
    }

    /// Emit everything that is only known once the response has ended
    fn finish(self: *StreamState) void {
        if (self.is_text_active) self.emit(.{ .text_end = .{ .id = "0" } });
        for (self.tool_calls.items) |tool_call| {
            self.emit(.{ .tool_input_end = .{ .id = tool_call.id } });
            self.emit(.{ .tool_call = .{
                .tool_call_id = tool_call.id,
                .tool_name = tool_call.name,
                .input = if (tool_call.arguments.items.len > 0) tool_call.arguments.items else "{}",
            } });
        }
        self.emit(.{ .finish = .{
            .finish_reason = self.finish_reason,
            .usage = self.usage orelse lm.LanguageModelV3Usage.init(),
        } });
        self.callbacks.on_complete(self.callbacks.ctx, null);
    }
};

/// Serialize request to JSON - manually to avoid HashMap serialization issues
fn serializeRequest(allocator: std.mem.Allocator, request: api.OpenAIChatRequest) ![]const u8 {
    var obj = json_value.JsonObject.init(allocator);

    try obj.put("model", .{ .string = request.model });

    // Serialize messages array
    var messages_list = std.ArrayList(json_value.JsonValue).empty;
    for (request.messages) |msg| {
        var msg_obj = json_value.JsonObject.init(allocator);
        try msg_obj.put("role", .{ .string = msg.role });
        if (msg.content) |content| {
            switch (content) {
                .text => |t| try msg_obj.put("content", .{ .string = t }),
                .parts => |parts| {
                    var parts_list = std.ArrayList(json_value.JsonValue).empty;
                    for (parts) |part| {
                        var part_obj = json_value.JsonObject.init(allocator);
                        switch (part) {
                            .text => |tp| {
                                try part_obj.put("type", .{ .string = "text" });
                                try part_obj.put("text", .{ .string = tp.text });
                            },
                            .image_url => |ip| {
                                try part_obj.put("type", .{ .string = "image_url" });
                                var img_obj = json_value.JsonObject.init(allocator);
                                try img_obj.put("url", .{ .string = ip.image_url.url });
                                if (ip.image_url.detail) |d| try img_obj.put("detail", .{ .string = d });
                                try part_obj.put("image_url", .{ .object = img_obj });
                            },
                        }
                        try parts_list.append(allocator, .{ .object = part_obj });
                    }
                    try msg_obj.put("content", .{ .array = try parts_list.toOwnedSlice(allocator) });
                },
            }
        }
        if (msg.name) |n| try msg_obj.put("name", .{ .string = n });
        if (msg.tool_call_id) |tid| try msg_obj.put("tool_call_id", .{ .string = tid });
        if (msg.tool_calls) |tcs| {
            var tcs_list = std.ArrayList(json_value.JsonValue).empty;
            for (tcs) |tc| {
                var tc_obj = json_value.JsonObject.init(allocator);
                if (tc.id) |id| try tc_obj.put("id", .{ .string = id });
                try tc_obj.put("type", .{ .string = tc.type });
                var fn_obj = json_value.JsonObject.init(allocator);
                try fn_obj.put("name", .{ .string = tc.function.name });
                if (tc.function.arguments) |args| try fn_obj.put("arguments", .{ .string = args });
                try tc_obj.put("function", .{ .object = fn_obj });
                try tcs_list.append(allocator, .{ .object = tc_obj });
            }
            try msg_obj.put("tool_calls", .{ .array = try tcs_list.toOwnedSlice(allocator) });
        }
        try messages_list.append(allocator, .{ .object = msg_obj });
    }
    try obj.put("messages", .{ .array = try messages_list.toOwnedSlice(allocator) });

    // Add optional fields
    if (request.max_tokens) |mt| try obj.put("max_tokens", .{ .integer = try provider_utils.safeCast(i64, mt) });
    if (request.max_completion_tokens) |mct| try obj.put("max_completion_tokens", .{ .integer = try provider_utils.safeCast(i64, mct) });
    if (request.temperature) |t| try obj.put("temperature", .{ .float = t });
    if (request.top_p) |tp| try obj.put("top_p", .{ .float = tp });
    if (request.frequency_penalty) |fp| try obj.put("frequency_penalty", .{ .float = fp });
    if (request.presence_penalty) |pp| try obj.put("presence_penalty", .{ .float = pp });
    if (request.seed) |s| try obj.put("seed", .{ .integer = try provider_utils.safeCast(i64, s) });

    if (request.stop) |stops| {
        var stop_list = std.ArrayList(json_value.JsonValue).empty;
        for (stops) |s| try stop_list.append(allocator, .{ .string = s });
        try obj.put("stop", .{ .array = try stop_list.toOwnedSlice(allocator) });
    }

    if (request.tools) |tools| {
        var tools_list = std.ArrayList(json_value.JsonValue).empty;
        for (tools) |tool| {
            var tool_obj = json_value.JsonObject.init(allocator);
            try tool_obj.put("type", .{ .string = tool.type });
            var fn_obj = json_value.JsonObject.init(allocator);
            try fn_obj.put("name", .{ .string = tool.function.name });
            if (tool.function.description) |d| try fn_obj.put("description", .{ .string = d });
            if (tool.function.parameters) |p| try fn_obj.put("parameters", p);
            if (tool.function.strict) |st| try fn_obj.put("strict", .{ .bool = st });
            try tool_obj.put("function", .{ .object = fn_obj });
            try tools_list.append(allocator, .{ .object = tool_obj });
        }
        try obj.put("tools", .{ .array = try tools_list.toOwnedSlice(allocator) });
    }

    if (request.tool_choice) |tc| {
        switch (tc) {
            .auto => |a| try obj.put("tool_choice", .{ .string = a }),
            .none => |n| try obj.put("tool_choice", .{ .string = n }),
            .required => |r| try obj.put("tool_choice", .{ .string = r }),
            .function => |f| {
                var tc_obj = json_value.JsonObject.init(allocator);
                try tc_obj.put("type", .{ .string = f.type });
                var fn_obj = json_value.JsonObject.init(allocator);
                try fn_obj.put("name", .{ .string = f.function.name });
                try tc_obj.put("function", .{ .object = fn_obj });
                try obj.put("tool_choice", .{ .object = tc_obj });
            },
        }
    }

    if (request.response_format) |rf| {
        switch (rf) {
            .text => |t| {
                var rf_obj = json_value.JsonObject.init(allocator);
                try rf_obj.put("type", .{ .string = t.type });
                try obj.put("response_format", .{ .object = rf_obj });
            },
            .json_object => |jo| {
                var rf_obj = json_value.JsonObject.init(allocator);
                try rf_obj.put("type", .{ .string = jo.type });
                try obj.put("response_format", .{ .object = rf_obj });
            },
            .json_schema => |js| {
                var rf_obj = json_value.JsonObject.init(allocator);
                try rf_obj.put("type", .{ .string = js.type });
                var schema_obj = json_value.JsonObject.init(allocator);
                try schema_obj.put("name", .{ .string = js.json_schema.name });
                if (js.json_schema.description) |d| try schema_obj.put("description", .{ .string = d });
                try schema_obj.put("schema", js.json_schema.schema);
                try schema_obj.put("strict", .{ .bool = js.json_schema.strict });
                try rf_obj.put("json_schema", .{ .object = schema_obj });
                try obj.put("response_format", .{ .object = rf_obj });
            },
        }
    }

    if (request.stream) try obj.put("stream", .{ .bool = true });
    if (request.stream_options) |so| {
        var so_obj = json_value.JsonObject.init(allocator);
        try so_obj.put("include_usage", .{ .bool = so.include_usage });
        try obj.put("stream_options", .{ .object = so_obj });
    }

    if (request.logprobs) |lp| try obj.put("logprobs", .{ .bool = lp });
    if (request.top_logprobs) |tlp| try obj.put("top_logprobs", .{ .integer = try provider_utils.safeCast(i64, tlp) });
    if (request.user) |u| try obj.put("user", .{ .string = u });
    if (request.store) |st| try obj.put("store", .{ .bool = st });
    if (request.reasoning_effort) |re| try obj.put("reasoning_effort", .{ .string = re });
    if (request.service_tier) |st| try obj.put("service_tier", .{ .string = st });
    if (request.verbosity) |v| try obj.put("verbosity", .{ .string = v });

    // Note: logit_bias and metadata (HashMap types) are not serialized here

    const json_val = json_value.JsonValue{ .object = obj };
    return json_val.stringify(allocator);
}

test "OpenAIChatLanguageModel basic" {
    const allocator = std.testing.allocator;

    const config = config_mod.OpenAIConfig{
        .provider = "openai.chat",
        .base_url = "https://api.openai.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.OpenAIConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
    };

    const model = OpenAIChatLanguageModel.init(allocator, "gpt-4o", config);
    try std.testing.expectEqualStrings("openai.chat", model.getProvider());
    try std.testing.expectEqualStrings("gpt-4o", model.getModelId());
}

test "OpenAI response parsing - basic completion" {
    const allocator = std.testing.allocator;
    const response_json =
        \\{"id":"chatcmpl-123","object":"chat.completion","created":1677652288,"model":"gpt-4o","choices":[{"index":0,"message":{"role":"assistant","content":"Hello! How can I help?"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":8,"total_tokens":18}}
    ;

    const parsed = std.json.parseFromSlice(api.OpenAIChatResponse, allocator, response_json, .{}) catch |err| {
        std.debug.print("Parse error: {}\n", .{err});
        return err;
    };
    defer parsed.deinit();
    const response = parsed.value;

    try std.testing.expectEqualStrings("chatcmpl-123", response.id);
    try std.testing.expectEqualStrings("gpt-4o", response.model);
    try std.testing.expectEqual(@as(usize, 1), response.choices.len);
    try std.testing.expectEqualStrings("Hello! How can I help?", response.choices[0].message.content.?);
    try std.testing.expectEqualStrings("stop", response.choices[0].finish_reason.?);
    try std.testing.expectEqual(@as(u64, 10), response.usage.?.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 8), response.usage.?.completion_tokens);
}

test "OpenAI response parsing - with tool calls" {
    const allocator = std.testing.allocator;
    const response_json =
        \\{"id":"chatcmpl-456","object":"chat.completion","created":1677652288,"model":"gpt-4o","choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_123","type":"function","function":{"name":"get_weather","arguments":"{\"location\":\"NYC\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":15,"completion_tokens":20,"total_tokens":35}}
    ;

    const parsed = try std.json.parseFromSlice(api.OpenAIChatResponse, allocator, response_json, .{});
    defer parsed.deinit();
    const response = parsed.value;

    try std.testing.expectEqual(@as(usize, 1), response.choices.len);
    try std.testing.expect(response.choices[0].message.content == null);
    try std.testing.expectEqual(@as(usize, 1), response.choices[0].message.tool_calls.?.len);

    const tool_call = response.choices[0].message.tool_calls.?[0];
    try std.testing.expectEqualStrings("call_123", tool_call.id.?);
    try std.testing.expectEqualStrings("function", tool_call.type);
    try std.testing.expectEqualStrings("get_weather", tool_call.function.name);
    try std.testing.expectEqualStrings("{\"location\":\"NYC\"}", tool_call.function.arguments.?);
}

test "OpenAI finish reason mapping" {
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.stop, map_finish.mapOpenAIFinishReason("stop"));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.length, map_finish.mapOpenAIFinishReason("length"));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.tool_calls, map_finish.mapOpenAIFinishReason("tool_calls"));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.content_filter, map_finish.mapOpenAIFinishReason("content_filter"));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.other, map_finish.mapOpenAIFinishReason("unknown_reason"));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.unknown, map_finish.mapOpenAIFinishReason(null));
}

test "OpenAI reasoning model detection" {
    try std.testing.expect(options_mod.isReasoningModel("o1"));
    try std.testing.expect(options_mod.isReasoningModel("o1-mini"));
    try std.testing.expect(options_mod.isReasoningModel("o1-preview"));
    try std.testing.expect(options_mod.isReasoningModel("o3"));
    try std.testing.expect(options_mod.isReasoningModel("o3-mini"));
    try std.testing.expect(!options_mod.isReasoningModel("gpt-4o"));
    try std.testing.expect(!options_mod.isReasoningModel("gpt-4-turbo"));
    try std.testing.expect(!options_mod.isReasoningModel("gpt-3.5-turbo"));
}

test "OpenAI request serialization - basic" {
    // Use arena allocator since serializeRequest allocates many intermediate objects
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const request = api.OpenAIChatRequest{
        .model = "gpt-4o",
        .messages = &[_]api.OpenAIChatRequest.RequestMessage{
            .{ .role = "user", .content = .{ .text = "Hello" } },
        },
        .max_tokens = 100,
        .temperature = 0.7,
        .stream = false,
    };

    const body = try serializeRequest(allocator, request);

    // Parse back to verify structure
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});

    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("gpt-4o", obj.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 100), obj.get("max_tokens").?.integer);
    try std.testing.expect(obj.get("messages") != null);
}

test "OpenAI usage conversion" {
    const usage = api.OpenAIChatResponse.Usage{
        .prompt_tokens = 100,
        .completion_tokens = 50,
        .total_tokens = 150,
        .prompt_tokens_details = .{ .cached_tokens = 20 },
        .completion_tokens_details = .{ .reasoning_tokens = 10 },
    };

    const converted = api.convertOpenAIChatUsage(usage);
    try std.testing.expectEqual(@as(u64, 100), converted.input_tokens.total.?);
    try std.testing.expectEqual(@as(u64, 50), converted.output_tokens.total.?);
}

test "OpenAI streaming chunk parsing" {
    const allocator = std.testing.allocator;
    const chunk_json =
        \\{"id":"chatcmpl-123","object":"chat.completion.chunk","created":1677652288,"model":"gpt-4o","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello"},"finish_reason":null}]}
    ;

    const parsed = try std.json.parseFromSlice(api.OpenAIChatChunk, allocator, chunk_json, .{});
    defer parsed.deinit();
    const chunk = parsed.value;

    try std.testing.expectEqualStrings("chatcmpl-123", chunk.id.?);
    try std.testing.expectEqual(@as(usize, 1), chunk.choices.len);
    try std.testing.expectEqualStrings("Hello", chunk.choices[0].delta.content.?);
    try std.testing.expect(chunk.choices[0].finish_reason == null);
}

test "ErrorDiagnostic populated on HTTP 429 rate limit" {
    const allocator = std.testing.allocator;
    const ErrorDiagnostic = @import("provider").ErrorDiagnostic;

    var mock = provider_utils.MockHttpClient.init(allocator);
    defer mock.deinit();

    mock.setResponse(.{
        .status_code = 429,
        .body = "{\"error\":{\"message\":\"Rate limit exceeded\",\"type\":\"rate_limit_error\"}}",
    });

    const config = config_mod.OpenAIConfig{
        .provider = "openai.chat",
        .base_url = "https://api.openai.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.OpenAIConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
        .http_client = mock.asInterface(),
    };

    var model = OpenAIChatLanguageModel.init(allocator, "gpt-4o", config);

    const msg = try lm.userTextMessage(allocator, "Hello");
    defer allocator.free(msg.content.user);

    var diag: ErrorDiagnostic = .{};
    var lm_model = model.asLanguageModel();

    const CallbackCtx = struct { result: ?lm.LanguageModelV3.GenerateResult = null };
    var cb_ctx = CallbackCtx{};

    lm_model.doGenerate(
        .{
            .prompt = &.{msg},
            .error_diagnostic = &diag,
        },
        allocator,
        struct {
            fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
                const c: *CallbackCtx = @ptrCast(@alignCast(ctx.?));
                c.result = result;
            }
        }.onResult,
        @as(?*anyopaque, @ptrCast(&cb_ctx)),
    );

    // Should have failed
    try std.testing.expect(cb_ctx.result != null);
    switch (cb_ctx.result.?) {
        .failure => {},
        .success => try std.testing.expect(false),
    }

    // Diagnostic should be populated
    try std.testing.expectEqual(@as(?u16, 429), diag.status_code);
    try std.testing.expect(diag.kind == .rate_limit);
    try std.testing.expect(diag.is_retryable);
    try std.testing.expectEqualStrings("openai.chat", diag.provider.?);
    try std.testing.expectEqualStrings("Rate limit exceeded", diag.message().?);
    try std.testing.expect(diag.responseBody() != null);
}

test "ErrorDiagnostic populated on HTTP 401 authentication error" {
    const allocator = std.testing.allocator;
    const ErrorDiagnostic = @import("provider").ErrorDiagnostic;

    var mock = provider_utils.MockHttpClient.init(allocator);
    defer mock.deinit();

    mock.setResponse(.{
        .status_code = 401,
        .body = "{\"error\":{\"message\":\"Invalid API key\",\"type\":\"authentication_error\"}}",
    });

    const config = config_mod.OpenAIConfig{
        .provider = "openai.chat",
        .base_url = "https://api.openai.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.OpenAIConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
        .http_client = mock.asInterface(),
    };

    var model = OpenAIChatLanguageModel.init(allocator, "gpt-4o", config);

    const msg = try lm.userTextMessage(allocator, "Hello");
    defer allocator.free(msg.content.user);

    var diag: ErrorDiagnostic = .{};
    var lm_model = model.asLanguageModel();

    const CallbackCtx = struct { result: ?lm.LanguageModelV3.GenerateResult = null };
    var cb_ctx = CallbackCtx{};

    lm_model.doGenerate(
        .{
            .prompt = &.{msg},
            .error_diagnostic = &diag,
        },
        allocator,
        struct {
            fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
                const c: *CallbackCtx = @ptrCast(@alignCast(ctx.?));
                c.result = result;
            }
        }.onResult,
        @as(?*anyopaque, @ptrCast(&cb_ctx)),
    );

    // Diagnostic should indicate auth error
    try std.testing.expectEqual(@as(?u16, 401), diag.status_code);
    try std.testing.expect(diag.kind == .authentication);
    try std.testing.expect(!diag.is_retryable);
    try std.testing.expectEqualStrings("Invalid API key", diag.message().?);
}

test "ErrorDiagnostic populated on network error" {
    const allocator = std.testing.allocator;
    const ErrorDiagnostic = @import("provider").ErrorDiagnostic;

    var mock = provider_utils.MockHttpClient.init(allocator);
    defer mock.deinit();

    mock.setError(.{
        .kind = .connection_failed,
        .message = "Connection refused",
    });

    const config = config_mod.OpenAIConfig{
        .provider = "openai.chat",
        .base_url = "https://api.openai.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.OpenAIConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
        .http_client = mock.asInterface(),
    };

    var model = OpenAIChatLanguageModel.init(allocator, "gpt-4o", config);

    const msg = try lm.userTextMessage(allocator, "Hello");
    defer allocator.free(msg.content.user);

    var diag: ErrorDiagnostic = .{};
    var lm_model = model.asLanguageModel();

    const CallbackCtx = struct { result: ?lm.LanguageModelV3.GenerateResult = null };
    var cb_ctx = CallbackCtx{};

    lm_model.doGenerate(
        .{
            .prompt = &.{msg},
            .error_diagnostic = &diag,
        },
        allocator,
        struct {
            fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
                const c: *CallbackCtx = @ptrCast(@alignCast(ctx.?));
                c.result = result;
            }
        }.onResult,
        @as(?*anyopaque, @ptrCast(&cb_ctx)),
    );

    // Diagnostic should indicate network error
    try std.testing.expect(diag.kind == .network);
    try std.testing.expectEqualStrings("Connection refused", diag.message().?);
    try std.testing.expectEqualStrings("openai.chat", diag.provider.?);
}

test "ErrorDiagnostic populated on HTTP 500 server error" {
    const allocator = std.testing.allocator;
    const ErrorDiagnostic = @import("provider").ErrorDiagnostic;

    var mock = provider_utils.MockHttpClient.init(allocator);
    defer mock.deinit();

    mock.setResponse(.{
        .status_code = 500,
        .body = "Internal Server Error",
    });

    const config = config_mod.OpenAIConfig{
        .provider = "openai.chat",
        .base_url = "https://api.openai.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.OpenAIConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
        .http_client = mock.asInterface(),
    };

    var model = OpenAIChatLanguageModel.init(allocator, "gpt-4o", config);

    const msg = try lm.userTextMessage(allocator, "Hello");
    defer allocator.free(msg.content.user);

    var diag: ErrorDiagnostic = .{};
    var lm_model = model.asLanguageModel();

    const CallbackCtx = struct { result: ?lm.LanguageModelV3.GenerateResult = null };
    var cb_ctx = CallbackCtx{};

    lm_model.doGenerate(
        .{
            .prompt = &.{msg},
            .error_diagnostic = &diag,
        },
        allocator,
        struct {
            fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
                const c: *CallbackCtx = @ptrCast(@alignCast(ctx.?));
                c.result = result;
            }
        }.onResult,
        @as(?*anyopaque, @ptrCast(&cb_ctx)),
    );

    // Diagnostic should indicate server error
    try std.testing.expectEqual(@as(?u16, 500), diag.status_code);
    try std.testing.expect(diag.kind == .server_error);
    try std.testing.expect(diag.is_retryable);
    // Non-JSON body falls back to status text
    try std.testing.expectEqualStrings("Internal Server Error", diag.message().?);
}
