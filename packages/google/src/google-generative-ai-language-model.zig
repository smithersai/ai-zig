const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");

const config_mod = @import("google-config.zig");
const options_mod = @import("google-generative-ai-options.zig");
const convert = @import("convert-to-google-generative-ai-messages.zig");
const prepare_tools = @import("google-prepare-tools.zig");
const map_finish = @import("map-google-generative-ai-finish-reason.zig");
const response_types = @import("google-generative-ai-response.zig");

/// Google Generative AI Language Model
pub const GoogleGenerativeAILanguageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.GoogleGenerativeAIConfig,

    /// Create a new Google Generative AI language model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.GoogleGenerativeAIConfig,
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

    /// Get the model path for API calls
    pub fn getModelPath(self: *const Self) []const u8 {
        // For tuned models, use the full path
        if (std.mem.startsWith(u8, self.model_id, "tunedModels/")) {
            return self.model_id;
        }
        return self.model_id;
    }

    /// Generate content (non-streaming)
    pub fn doGenerate(
        self: *const Self,
        call_options: lm.LanguageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        // Build the request
        const request = self.buildRequest(request_allocator, call_options) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Make the API call
        const url = std.fmt.allocPrint(
            request_allocator,
            "{s}/models/{s}:generateContent",
            .{ self.config.base_url, self.getModelPath() },
        ) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        const response_body = self.config.postJson(request_allocator, url, request.body, call_options.headers, call_options.error_diagnostic) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Parse response
        const parsed = response_types.GoogleGenerateContentResponse.fromJson(request_allocator, response_body) catch {
            callback(callback_context, .{ .failure = error.InvalidResponse });
            return;
        };
        const response = parsed.value;

        // Extract content from response
        var content = std.ArrayList(lm.LanguageModelV3Content).empty;

        if (response.candidates) |candidates| {
            if (candidates.len > 0) {
                const candidate = candidates[0];

                if (candidate.content) |resp_content| {
                    if (resp_content.parts) |parts| {
                        for (parts) |part| {
                            // Handle text
                            if (part.text) |text| {
                                if (text.len > 0) {
                                    const text_copy = result_allocator.dupe(u8, text) catch |err| {
                                        callback(callback_context, .{ .failure = err });
                                        return;
                                    };
                                    content.append(result_allocator, .{
                                        .text = .{ .text = text_copy },
                                    }) catch |err| {
                                        callback(callback_context, .{ .failure = err });
                                        return;
                                    };
                                }
                            }

                            // Handle function calls
                            if (part.functionCall) |fc| {
                                var args_str: []const u8 = "{}";
                                if (fc.args) |args| {
                                    var args_buffer: std.Io.Writer.Allocating = .init(request_allocator);
                                    std.json.Stringify.value(args, .{}, &args_buffer.writer) catch |err| {
                                        callback(callback_context, .{ .failure = err });
                                        return;
                                    };
                                    args_str = result_allocator.dupe(u8, args_buffer.written()) catch |err| {
                                        callback(callback_context, .{ .failure = err });
                                        return;
                                    };
                                }
                                content.append(result_allocator, .{
                                    .tool_call = .{
                                        .tool_call_id = provider_utils.generateId(result_allocator) catch |err| {
                                            callback(callback_context, .{ .failure = err });
                                            return;
                                        },
                                        .tool_name = result_allocator.dupe(u8, fc.name) catch |err| {
                                            callback(callback_context, .{ .failure = err });
                                            return;
                                        },
                                        .input = args_str,
                                    },
                                }) catch |err| {
                                    callback(callback_context, .{ .failure = err });
                                    return;
                                };
                            }
                        }
                    }
                }
            }
        }

        // Extract usage
        var usage = lm.LanguageModelV3Usage.init();
        if (response.usageMetadata) |meta| {
            if (meta.promptTokenCount) |ptc| usage.input_tokens.total = ptc;
            if (meta.candidatesTokenCount) |ctc| usage.output_tokens.total = ctc;
        }

        // Get finish reason
        const has_tool_calls = for (content.items) |item| {
            if (item == .tool_call) break true;
        } else false;
        var finish_reason: lm.LanguageModelV3FinishReason = .unknown;
        if (response.candidates) |candidates| {
            if (candidates.len > 0) {
                if (candidates[0].finishReason) |fr| {
                    finish_reason = map_finish.mapGoogleGenerativeAIFinishReason(fr, has_tool_calls);
                }
            }
        }

        const result = lm.LanguageModelV3.GenerateSuccess{
            .content = content.toOwnedSlice(result_allocator) catch &[_]lm.LanguageModelV3Content{},
            .finish_reason = finish_reason,
            .usage = usage,
            .warnings = shared.SharedV3Warning.cloneSlice(result_allocator, request.warnings) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            },
        };

        callback(callback_context, .{ .success = result });
    }

    /// Stream state for SSE parsing
    const StreamState = struct {
        callbacks: lm.LanguageModelV3.StreamCallbacks,
        /// Allocates what the emitted parts refer to
        result_allocator: std.mem.Allocator,
        is_text_active: bool = false,
        has_tool_calls: bool = false,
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
            const response = std.json.parseFromSliceLeaky(response_types.GoogleGenerateContentResponse, self.result_allocator, data, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.emit(.{ .@"error" = .{ .err = err, .message = "Failed to parse SSE chunk JSON" } });
                return;
            };

            if (response.usageMetadata) |meta| {
                if (meta.promptTokenCount) |count| self.usage.input_tokens.total = count;
                if (meta.candidatesTokenCount) |count| self.usage.output_tokens.total = count;
            }
            const candidates = response.candidates orelse return;
            if (candidates.len == 0) return;
            if (candidates[0].content) |content| {
                for (content.parts orelse &.{}) |part| {
                    if (part.text) |text| self.emitText(text);
                    if (part.functionCall) |call| {
                        self.has_tool_calls = true;
                        const input = if (call.args) |args| try std.json.Stringify.valueAlloc(self.result_allocator, args, .{}) else "{}";
                        self.emitToolCall(try provider_utils.generateId(self.result_allocator), call.name, input);
                    }
                }
            }
            if (candidates[0].finishReason) |reason| {
                self.finish_reason = map_finish.mapGoogleGenerativeAIFinishReason(reason, self.has_tool_calls);
            }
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
        const url = try std.fmt.allocPrint(
            request_allocator,
            "{s}/models/{s}:streamGenerateContent?alt=sse",
            .{ self.config.base_url, self.getModelPath() },
        );
        const request = try self.buildRequest(request_allocator, call_options);
        callbacks.on_part(callbacks.ctx, .{ .stream_start = .{
            .warnings = try shared.SharedV3Warning.cloneSlice(result_allocator, request.warnings),
        } });
        const body = request.body;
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

    /// Build the request body for the API call
    fn buildRequest(
        self: *const Self,
        allocator: std.mem.Allocator,
        call_options: lm.LanguageModelV3CallOptions,
    ) !PreparedRequest {
        var body = std.json.ObjectMap.empty;
        var warnings = std.ArrayList(shared.SharedV3Warning).empty;

        // Convert messages
        const is_gemma = options_mod.isGemmaModel(self.model_id);
        const converted = try convert.convertToGoogleGenerativeAIMessages(
            allocator,
            call_options.prompt,
            .{ .is_gemma_model = is_gemma },
        );

        // Add contents
        var contents_array = std.json.Array.init(allocator);
        for (converted.contents) |content| {
            var content_obj = std.json.ObjectMap.empty;
            try content_obj.put(allocator, "role", .{ .string = content.role });

            var parts_array = std.json.Array.init(allocator);
            for (content.parts) |part| {
                const part_json = try @import("google-generative-ai-prompt.zig").serializeContentPart(allocator, part);
                try parts_array.append(part_json);
            }
            try content_obj.put(allocator, "parts", .{ .array = parts_array });

            try contents_array.append(.{ .object = content_obj });
        }
        try body.put(allocator, "contents", .{ .array = contents_array });

        // Add system instruction if present
        if (converted.system_instruction) |sys| {
            var sys_obj = std.json.ObjectMap.empty;
            var sys_parts = std.json.Array.init(allocator);
            for (sys.parts) |part| {
                var part_obj = std.json.ObjectMap.empty;
                try part_obj.put(allocator, "text", .{ .string = part.text });
                try sys_parts.append(.{ .object = part_obj });
            }
            try sys_obj.put(allocator, "parts", .{ .array = sys_parts });
            try body.put(allocator, "systemInstruction", .{ .object = sys_obj });
        }

        // Add generation config
        var gen_config = std.json.ObjectMap.empty;

        if (call_options.max_output_tokens) |max_tokens| {
            try gen_config.put(allocator, "maxOutputTokens", .{ .integer = try provider_utils.safeCast(i64, max_tokens) });
        }
        if (call_options.temperature) |temp| {
            try gen_config.put(allocator, "temperature", .{ .float = temp });
        }
        if (call_options.top_p) |top_p| {
            try gen_config.put(allocator, "topP", .{ .float = top_p });
        }
        if (call_options.top_k) |top_k| {
            try gen_config.put(allocator, "topK", .{ .integer = try provider_utils.safeCast(i64, top_k) });
        }
        if (call_options.frequency_penalty) |freq| {
            try gen_config.put(allocator, "frequencyPenalty", .{ .float = freq });
        }
        if (call_options.presence_penalty) |pres| {
            try gen_config.put(allocator, "presencePenalty", .{ .float = pres });
        }
        if (call_options.seed) |seed| {
            try gen_config.put(allocator, "seed", .{ .integer = try provider_utils.safeCast(i64, seed) });
        }
        if (call_options.stop_sequences) |stops| {
            var stops_array = std.json.Array.init(allocator);
            for (stops) |stop| {
                try stops_array.append(.{ .string = stop });
            }
            try gen_config.put(allocator, "stopSequences", .{ .array = stops_array });
        }

        // Add response format
        switch (call_options.response_format) {
            .json => |json_fmt| {
                try gen_config.put(allocator, "responseMimeType", .{ .string = "application/json" });
                if (json_fmt.schema) |schema| {
                    try gen_config.put(allocator, "responseSchema", try schema.toStdJson(allocator));
                }
            },
            .text => {},
        }

        if (gen_config.count() > 0) {
            try body.put(allocator, "generationConfig", .{ .object = gen_config });
        }

        // Add tools
        const tools_result = try prepare_tools.prepareTools(
            allocator,
            call_options.tools,
            call_options.tool_choice,
            self.model_id,
        );
        try warnings.appendSlice(allocator, tools_result.tool_warnings);

        if (tools_result.function_declarations) |decls| {
            var tools_array = std.json.Array.init(allocator);
            var func_decls_obj = std.json.ObjectMap.empty;
            var func_decls_array = std.json.Array.init(allocator);

            for (decls) |decl| {
                var decl_obj = std.json.ObjectMap.empty;
                try decl_obj.put(allocator, "name", .{ .string = decl.name });
                try decl_obj.put(allocator, "description", .{ .string = decl.description });
                try decl_obj.put(allocator, "parameters", try decl.parameters.toStdJson(allocator));
                try func_decls_array.append(.{ .object = decl_obj });
            }

            try func_decls_obj.put(allocator, "functionDeclarations", .{ .array = func_decls_array });
            try tools_array.append(.{ .object = func_decls_obj });
            try body.put(allocator, "tools", .{ .array = tools_array });
        }

        if (tools_result.provider_tools) |prov_tools| {
            var tools_array = std.json.Array.init(allocator);
            for (prov_tools) |prov_tool| {
                const field = switch (prov_tool) {
                    .google_search => "googleSearch",
                    .code_execution => "codeExecution",
                    .url_context => "urlContext",
                    .google_maps => "googleMaps",
                    // No request format is implemented for these
                    .google_search_retrieval, .enterprise_web_search, .file_search, .vertex_rag_store => {
                        try warnings.append(allocator, .{ .unsupported = .{
                            .feature = try std.fmt.allocPrint(allocator, "provider-defined tool google.{t}", .{prov_tool}),
                            .details = "not supported",
                        } });
                        continue;
                    },
                };
                var tool_obj = std.json.ObjectMap.empty;
                try tool_obj.put(allocator, field, .{ .object = std.json.ObjectMap.empty });
                try tools_array.append(.{ .object = tool_obj });
            }
            if (tools_array.items.len > 0) try body.put(allocator, "tools", .{ .array = tools_array });
        }

        if (tools_result.tool_config) |tc| {
            var tc_obj = std.json.ObjectMap.empty;
            if (tc.function_calling_config) |fcc| {
                var fcc_obj = std.json.ObjectMap.empty;
                try fcc_obj.put(allocator, "mode", .{ .string = fcc.mode.toString() });
                if (fcc.allowed_function_names) |names| {
                    var names_array = std.json.Array.init(allocator);
                    for (names) |name| {
                        try names_array.append(.{ .string = name });
                    }
                    try fcc_obj.put(allocator, "allowedFunctionNames", .{ .array = names_array });
                }
                try tc_obj.put(allocator, "functionCallingConfig", .{ .object = fcc_obj });
            }
            try body.put(allocator, "toolConfig", .{ .object = tc_obj });
        }

        // Add safety settings from provider options
        if (call_options.provider_options) |provider_options| {
            if (provider_options.get("google")) |google_opts| {
                if (google_opts.get("safety_settings")) |safety_value| {
                    if (safety_value == .array) {
                        var safety_arr = std.json.Array.init(allocator);
                        for (safety_value.array) |setting| {
                            if (setting == .object) {
                                var setting_obj = std.json.ObjectMap.empty;
                                if (setting.object.get("category")) |cat| {
                                    if (cat == .string) {
                                        try setting_obj.put(allocator, "category", .{ .string = cat.string });
                                    }
                                }
                                if (setting.object.get("threshold")) |thresh| {
                                    if (thresh == .string) {
                                        try setting_obj.put(allocator, "threshold", .{ .string = thresh.string });
                                    }
                                }
                                try safety_arr.append(.{ .object = setting_obj });
                            }
                        }
                        if (safety_arr.items.len > 0) {
                            try body.put(allocator, "safetySettings", .{ .array = safety_arr });
                        }
                    }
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

test "GoogleGenerativeAILanguageModel init" {
    const allocator = std.testing.allocator;

    var model = GoogleGenerativeAILanguageModel.init(
        allocator,
        "gemini-2.0-flash",
        .{},
    );

    try std.testing.expectEqualStrings("gemini-2.0-flash", model.getModelId());
    try std.testing.expectEqualStrings("google.generative-ai", model.getProvider());
}

test "GoogleGenerativeAILanguageModel getModelPath" {
    const allocator = std.testing.allocator;

    var model = GoogleGenerativeAILanguageModel.init(
        allocator,
        "gemini-2.0-flash",
        .{},
    );

    try std.testing.expectEqualStrings("gemini-2.0-flash", model.getModelPath());

    // Test tuned model
    var tuned_model = GoogleGenerativeAILanguageModel.init(
        allocator,
        "tunedModels/my-model",
        .{},
    );

    try std.testing.expectEqualStrings("tunedModels/my-model", tuned_model.getModelPath());
}

test "Google finish reason mapping via language model" {
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.stop, map_finish.mapGoogleGenerativeAIFinishReason("STOP", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.tool_calls, map_finish.mapGoogleGenerativeAIFinishReason("STOP", true));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.length, map_finish.mapGoogleGenerativeAIFinishReason("MAX_TOKENS", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.content_filter, map_finish.mapGoogleGenerativeAIFinishReason("SAFETY", false));
    try std.testing.expectEqual(lm.LanguageModelV3FinishReason.unknown, map_finish.mapGoogleGenerativeAIFinishReason(null, false));
}

test "Google response parsing integration" {
    const allocator = std.testing.allocator;
    const response_json =
        \\{"candidates":[{"content":{"parts":[{"text":"Hello!"}],"role":"model"},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5,"totalTokenCount":15}}
    ;

    const parsed = try response_types.GoogleGenerateContentResponse.fromJson(allocator, response_json);
    defer parsed.deinit();
    const response = parsed.value;

    try std.testing.expect(response.candidates != null);
    try std.testing.expectEqual(@as(usize, 1), response.candidates.?.len);
    try std.testing.expectEqualStrings("STOP", response.candidates.?[0].finishReason.?);
    try std.testing.expect(response.usageMetadata != null);
    try std.testing.expectEqual(@as(u64, 10), response.usageMetadata.?.promptTokenCount.?);
    try std.testing.expectEqual(@as(u64, 5), response.usageMetadata.?.candidatesTokenCount.?);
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

test "tools that are not sent are reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mock = provider_utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"candidates":[{"content":{"role":"model","parts":[{"text":"hi"}]},"finishReason":"STOP"}]}
    });
    mock.setStreamingChunks(&.{"data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"hi\"}]},\"finishReason\":\"STOP\"}]}\n\n"});
    const tools = [_]lm.LanguageModelV3CallOptions.Tool{
        .{ .provider = .{ .id = "google.google_search", .name = "search", .args = .init(a) } },
        .{ .provider = .{ .id = "google.file_search", .name = "google.file_search", .args = .init(a) } },
        .{ .provider = .{ .id = "openai.web_search", .name = "web_search", .args = .init(a) } },
    };
    // The storage stays mapped, so a warning that still points into it reads zeros.
    const storage = try a.alloc(u8, 256 * 1024);
    for ([_]bool{ false, true }) |stream| {
        var requests = std.heap.FixedBufferAllocator.init(storage);
        var model = GoogleGenerativeAILanguageModel.init(requests.allocator(), "gemini-2.5-flash", .{ .http_client = mock.asInterface() });
        var log: WarningLog = .{};
        const options: lm.LanguageModelV3CallOptions = .{ .prompt = &.{}, .tools = &tools };
        if (stream) {
            model.asLanguageModel().doStream(options, a, log.callbacks());
        } else {
            model.asLanguageModel().doGenerate(options, a, WarningLog.onResult, &log);
        }
        @memset(storage, 0);
        try std.testing.expectEqual(null, log.failure);
        const body = try std.json.parseFromSliceLeaky(std.json.Value, a, mock.lastRequest().?.body.?, .{});
        try std.testing.expectEqual(2, log.warnings.len);
        try std.testing.expectEqualStrings("provider-defined tool web_search", log.warnings[0].unsupported.feature);
        try std.testing.expectEqualStrings("provider-defined tool google.file_search", log.warnings[1].unsupported.feature);
        const sent = body.object.get("tools").?.array.items;
        try std.testing.expectEqual(1, sent.len);
        try std.testing.expect(sent[0].object.contains("googleSearch"));
    }
}

test "a forced tool is named in the request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mock = provider_utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body = "{\"candidates\":[]}" });
    const tools = [_]lm.LanguageModelV3CallOptions.Tool{
        .{ .function = .{ .name = "weather", .input_schema = .{ .object = .init(a) } } },
    };
    const prompt = [_]lm.LanguageModelV3Message{try lm.userTextMessage(a, "Weather?")};
    var model = GoogleGenerativeAILanguageModel.init(std.testing.allocator, "gemini-2.5-flash", .{ .http_client = mock.asInterface() });
    var log = WarningLog{};
    model.asLanguageModel().doGenerate(.{
        .prompt = &prompt,
        .tools = &tools,
        .tool_choice = .{ .tool = .{ .tool_name = "weather" } },
    }, a, WarningLog.onResult, &log);

    try std.testing.expectEqual(null, log.failure);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, a, mock.lastRequest().?.body.?, .{});
    const config = body.object.get("toolConfig").?.object.get("functionCallingConfig").?.object;
    try std.testing.expectEqualStrings("ANY", config.get("mode").?.string);
    const names = config.get("allowedFunctionNames").?.array.items;
    try std.testing.expectEqual(1, names.len);
    try std.testing.expectEqualStrings("weather", names[0].string);
}
