const std = @import("std");
const embedding = @import("provider").embedding_model;
const postJson = @import("transport.zig").postJson;
const provider_utils = @import("provider-utils");

const config_mod = @import("openai-compatible-config.zig");

/// OpenAI-compatible Embedding Model
pub const OpenAICompatibleEmbeddingModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.OpenAICompatibleConfig,

    pub const max_embeddings_per_call: usize = 2048;
    pub const supports_parallel_calls: bool = true;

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

    pub fn getMaxEmbeddingsPerCall(
        self: *const Self,
        callback: *const fn (?*anyopaque, ?u32) void,
        ctx: ?*anyopaque,
    ) void {
        _ = self;
        callback(ctx, provider_utils.safeCast(u32, max_embeddings_per_call) catch null);
    }

    pub fn getSupportsParallelCalls(
        self: *const Self,
        callback: *const fn (?*anyopaque, bool) void,
        ctx: ?*anyopaque,
    ) void {
        _ = self;
        callback(ctx, supports_parallel_calls);
    }

    pub fn doEmbed(
        self: *Self,
        options: embedding.EmbeddingModelCallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, embedding.EmbeddingModelV3.EmbedResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const result = self.embed(options, result_allocator) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        callback(callback_context, .{ .success = result });
    }

    fn embed(self: *Self, options: embedding.EmbeddingModelCallOptions, allocator: std.mem.Allocator) !embedding.EmbeddingModelV3.EmbedSuccess {
        const count = options.values.len;
        if (count > max_embeddings_per_call) return error.TooManyEmbeddingValues;
        if (count == 0) return .{ .embeddings = &.{} };

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const Response = struct {
            data: []const struct { index: usize, embedding: []const f32 },
            usage: ?struct { prompt_tokens: ?u64 = null, total_tokens: ?u64 = null } = null,
        };
        const url = try config_mod.buildEmbeddingsUrl(scratch, self.config.base_url);
        const response = try postJson(Response, scratch, &self.config, url, .{ .model = self.model_id, .input = options.values }, options.headers, options.error_diagnostic);
        if (response.data.len != count) return error.InvalidResponse;
        const dimensions = response.data[0].embedding.len;
        if (dimensions == 0) return error.InvalidResponse;
        const vectors = try allocator.alloc(embedding.EmbeddingModelV3Embedding, count);
        @memset(vectors, &.{});
        errdefer {
            for (vectors) |vector| allocator.free(vector);
            allocator.free(vectors);
        }
        for (response.data) |row| {
            if (row.index >= count or vectors[row.index].len != 0 or row.embedding.len != dimensions) return error.InvalidResponse;
            for (row.embedding) |value| if (!std.math.isFinite(value)) return error.InvalidResponse;
            vectors[row.index] = try allocator.dupe(f32, row.embedding);
        }
        const tokens = if (response.usage) |u| u.prompt_tokens orelse u.total_tokens else null;
        return .{
            .embeddings = vectors,
            .usage = if (tokens) |n| .{ .tokens = n } else null,
        };
    }

    pub fn asEmbeddingModel(self: *Self) embedding.EmbeddingModelV3 {
        return .{
            .vtable = &vtable,
            .impl = self,
        };
    }

    const vtable = embedding.EmbeddingModelV3.VTable{
        .doEmbed = doEmbedVtable,
        .getModelId = getModelIdVtable,
        .getProvider = getProviderVtable,
        .getMaxEmbeddingsPerCall = getMaxEmbeddingsPerCallVtable,
        .getSupportsParallelCalls = getSupportsParallelCallsVtable,
    };

    fn doEmbedVtable(
        impl: *anyopaque,
        options: embedding.EmbeddingModelCallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, embedding.EmbeddingModelV3.EmbedResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.doEmbed(options, result_allocator, callback, callback_context);
    }

    fn getModelIdVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getModelId();
    }

    fn getProviderVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getProvider();
    }

    fn getMaxEmbeddingsPerCallVtable(
        impl: *anyopaque,
        callback: *const fn (?*anyopaque, ?u32) void,
        ctx: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.getMaxEmbeddingsPerCall(callback, ctx);
    }

    fn getSupportsParallelCallsVtable(
        impl: *anyopaque,
        callback: *const fn (?*anyopaque, bool) void,
        ctx: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.getSupportsParallelCalls(callback, ctx);
    }
};

test "OpenAICompatibleEmbeddingModel init" {
    const allocator = std.testing.allocator;

    var model = OpenAICompatibleEmbeddingModel.init(
        allocator,
        "text-embedding-3-small",
        .{ .base_url = "https://api.example.com/v1" },
    );

    try std.testing.expectEqualStrings("text-embedding-3-small", model.getModelId());
}
