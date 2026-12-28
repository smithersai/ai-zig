const std = @import("std");
const provider_utils = @import("provider-utils");
const em = @import("provider").embedding_model;
const shared = @import("provider").shared;
const transport = @import("../response-capture.zig");

const api = @import("openai-embedding-api.zig");
const options_mod = @import("openai-embedding-options.zig");
const config_mod = @import("../openai-config.zig");
const error_mod = @import("../openai-error.zig");

/// OpenAI Embedding Model implementation
pub const OpenAIEmbeddingModel = struct {
    const Self = @This();

    /// Model ID
    model_id: []const u8,

    /// Configuration
    config: config_mod.OpenAIConfig,

    /// Allocator for internal operations
    allocator: std.mem.Allocator,

    /// Maximum embeddings per call
    pub const max_embeddings_per_call: usize = 2048;

    /// Supports parallel calls
    pub const supports_parallel_calls: bool = true;

    pub const specification_version = "v3";

    /// Initialize a new OpenAI embedding model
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

    /// Get max embeddings per call (async callback-based)
    pub fn getMaxEmbeddingsPerCall(
        self: *const Self,
        callback: *const fn (?*anyopaque, ?u32) void,
        context: ?*anyopaque,
    ) void {
        _ = self;
        callback(context, max_embeddings_per_call);
    }

    /// Get supports parallel calls (async callback-based)
    pub fn getSupportsParallelCalls(
        self: *const Self,
        callback: *const fn (?*anyopaque, bool) void,
        context: ?*anyopaque,
    ) void {
        _ = self;
        callback(context, supports_parallel_calls);
    }

    /// Generate embeddings
    pub fn doEmbed(
        self: *const Self,
        call_options: em.EmbeddingModelCallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, em.EmbeddingModelV3.EmbedResult) void,
        context: ?*anyopaque,
    ) void {
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        // Check max embeddings
        if (call_options.values.len > max_embeddings_per_call) {
            callback(context, .{
                .failure = error.TooManyEmbeddingValues,
            });
            return;
        }

        const result = self.doEmbedInternal(request_allocator, result_allocator, call_options) catch |err| {
            callback(context, .{ .failure = err });
            return;
        };

        callback(context, .{ .success = result });
    }

    fn doEmbedInternal(
        self: *const Self,
        request_allocator: std.mem.Allocator,
        result_allocator: std.mem.Allocator,
        call_options: em.EmbeddingModelCallOptions,
    ) !em.EmbeddingModelV3.EmbedSuccess {
        // Dimensions would come from provider-specific options
        // For now, we don't extract dimensions from provider_options
        const dimensions: ?u32 = null;

        // Build request
        const request = api.OpenAITextEmbeddingRequest{
            .model = self.model_id,
            .input = call_options.values,
            .encoding_format = "float",
            .dimensions = dimensions,
            .user = null,
        };

        // Build URL
        const url = try self.config.buildUrl(request_allocator, "/embeddings", self.model_id);

        // Get headers
        var headers = try self.config.getHeaders(request_allocator);
        if (call_options.headers) |user_headers| try provider_utils.mergeHeaders(&headers, user_headers);

        // Make HTTP request
        const http_client = self.config.http_client orelse return error.NoHttpClient;

        // Serialize request body
        const body = try serializeRequest(request_allocator, request);

        // Make the request
        const response_body = try transport.post(
            http_client,
            url,
            headers,
            body,
            request_allocator,
            self.config.provider,
            call_options.error_diagnostic,
        );

        // Parse response
        const parsed = std.json.parseFromSlice(api.OpenAITextEmbeddingResponse, request_allocator, response_body, .{ .ignore_unknown_fields = true }) catch {
            return error.InvalidResponse;
        };
        const response = parsed.value;

        // Extract embeddings and sort by index
        if (response.data.len != call_options.values.len) return error.InvalidResponse;
        const embeddings = try result_allocator.alloc(em.EmbeddingModelV3Embedding, response.data.len);
        @memset(embeddings, &.{});
        errdefer {
            for (embeddings) |vector| result_allocator.free(vector);
            result_allocator.free(embeddings);
        }
        for (response.data) |item| {
            // The model and output dimensions apply to the entire request.
            if (item.embedding.len == 0 or item.embedding.len != response.data[0].embedding.len)
                return error.InvalidResponse;
            if (item.index >= embeddings.len or embeddings[item.index].len != 0)
                return error.InvalidResponse;
            embeddings[item.index] = try result_allocator.dupe(f32, item.embedding);
        }

        // Convert usage
        const usage: ?em.EmbeddingModelV3.Usage = if (response.usage) |u| .{
            .tokens = u.prompt_tokens,
        } else null;

        return .{
            .embeddings = embeddings,
            .usage = usage,
            .warnings = &[_]shared.SharedV3Warning{},
        };
    }

    /// Convert to EmbeddingModelV3 interface
    pub fn asEmbeddingModel(self: *Self) em.EmbeddingModelV3 {
        return .{
            .vtable = &vtable,
            .impl = self,
        };
    }

    const vtable = em.EmbeddingModelV3.VTable{
        .getProvider = getProviderVtable,
        .getModelId = getModelIdVtable,
        .getMaxEmbeddingsPerCall = getMaxEmbeddingsPerCallVtable,
        .getSupportsParallelCalls = getSupportsParallelCallsVtable,
        .doEmbed = doEmbedVtable,
    };

    fn getProviderVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getProvider();
    }

    fn getModelIdVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getModelId();
    }

    fn getMaxEmbeddingsPerCallVtable(
        impl: *anyopaque,
        callback: *const fn (?*anyopaque, ?u32) void,
        context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.getMaxEmbeddingsPerCall(callback, context);
    }

    fn getSupportsParallelCallsVtable(
        impl: *anyopaque,
        callback: *const fn (?*anyopaque, bool) void,
        context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.getSupportsParallelCalls(callback, context);
    }

    fn doEmbedVtable(
        impl: *anyopaque,
        call_options: em.EmbeddingModelCallOptions,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, em.EmbeddingModelV3.EmbedResult) void,
        context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.doEmbed(call_options, allocator, callback, context);
    }
};

/// Options for embedding (legacy compatibility)
pub const EmbedOptions = struct {
    dimensions: ?u32 = null,
    user: ?[]const u8 = null,
    headers: ?std.StringHashMap([]const u8) = null,
};

/// Result of embed call (legacy compatibility)
pub const EmbedResult = em.EmbeddingModelV3.EmbedResult;

/// Serialize request to JSON
fn serializeRequest(allocator: std.mem.Allocator, request: api.OpenAITextEmbeddingRequest) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, request, .{});
}

test "OpenAIEmbeddingModel basic" {
    const allocator = std.testing.allocator;

    const config = config_mod.OpenAIConfig{
        .provider = "openai.embedding",
        .base_url = "https://api.openai.com/v1",
        .headers_fn = struct {
            fn getHeaders(_: *const config_mod.OpenAIConfig, alloc: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
                return std.StringHashMap([]const u8).init(alloc);
            }
        }.getHeaders,
    };

    const model = OpenAIEmbeddingModel.init(allocator, "text-embedding-3-small", config);
    try std.testing.expectEqualStrings("openai.embedding", model.getProvider());
    try std.testing.expectEqualStrings("text-embedding-3-small", model.getModelId());
}
