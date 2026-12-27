const std = @import("std");
const embedding = @import("provider").embedding_model;

const config_mod = @import("bedrock-config.zig");

/// Amazon Bedrock Embedding Model
pub const BedrockEmbeddingModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.BedrockConfig,

    /// Maximum embeddings per call
    pub const max_embeddings_per_call: usize = 512;

    /// Supports parallel calls
    pub const supports_parallel_calls: bool = true;

    /// Create a new Bedrock embedding model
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

    /// Get the maximum embeddings per call
    pub fn getMaxEmbeddingsPerCall(self: *const Self) usize {
        _ = self;
        return max_embeddings_per_call;
    }

    /// Generate embeddings
    pub fn doEmbed(
        self: *Self,
        values: []const []const u8,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?embedding.EmbeddingModelV3.EmbedResult, ?anyerror, ?*anyopaque) void,
        callback_context: ?*anyopaque,
    ) void {
        const result = self.embed(values, result_allocator) catch |err| {
            callback(null, err, callback_context);
            return;
        };
        callback(.{ .success = result }, null, callback_context);
    }

    fn embed(self: *Self, values: []const []const u8, result_allocator: std.mem.Allocator) !embedding.EmbeddingModelV3.EmbedSuccess {
        if (values.len == 0) return error.InvalidInput;
        if (values.len > max_embeddings_per_call) return error.TooManyEmbeddingValues;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        // Determine if model is Titan or Cohere
        const is_titan = std.mem.indexOf(u8, self.model_id, "titan") != null;
        const is_cohere = std.mem.indexOf(u8, self.model_id, "cohere") != null;

        // Build URL
        const url = try config_mod.buildInvokeModelUrl(
            request_allocator,
            self.config.base_url,
            self.model_id,
        );

        // For Cohere, we can batch embeddings
        if (is_cohere and values.len > 1) {
            var body = std.json.ObjectMap.empty;

            var texts = std.json.Array.init(request_allocator);
            for (values) |value| {
                try texts.append(.{ .string = value });
            }
            try body.put(request_allocator, "texts", .{ .array = texts });
            try body.put(request_allocator, "input_type", .{ .string = "search_document" });

            _ = url;
            // Make request and parse response...
        } else if (is_titan) {
            // Titan processes one at a time
            var body = std.json.ObjectMap.empty;
            try body.put(request_allocator, "inputText", .{ .string = values[0] });

            _ = url;
            // Make request and parse response...
        }

        // For now, return placeholder results.
        const embeddings = try result_allocator.alloc(embedding.EmbeddingModelV3Embedding, values.len);
        errdefer result_allocator.free(embeddings);
        const dimensions: usize = if (is_titan) 1536 else if (is_cohere) 1024 else 768;
        for (embeddings, 0..) |*emb, i| {
            const vector = result_allocator.alloc(f32, dimensions) catch |err| {
                for (embeddings[0..i]) |previous| result_allocator.free(previous);
                return err;
            };
            @memset(vector, 0.0);
            emb.* = vector;
        }
        return .{ .embeddings = embeddings };
    }

    /// Convert to EmbeddingModelV3 interface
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
        ctx: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        const result = self.embed(options.values, result_allocator) catch |err| {
            callback(ctx, .{ .failure = err });
            return;
        };
        callback(ctx, .{ .success = result });
    }

    fn getModelIdVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getModelId();
    }

    fn getProviderVtable(impl: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(impl));
        return self.getProvider();
    }

    fn getMaxEmbeddingsPerCallVtable(_: *anyopaque, callback: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
        callback(ctx, max_embeddings_per_call);
    }

    fn getSupportsParallelCallsVtable(_: *anyopaque, callback: *const fn (?*anyopaque, bool) void, ctx: ?*anyopaque) void {
        callback(ctx, supports_parallel_calls);
    }
};

test "BedrockEmbeddingModel init" {
    const allocator = std.testing.allocator;

    var model = BedrockEmbeddingModel.init(
        allocator,
        "amazon.titan-embed-text-v2:0",
        .{ .base_url = "https://bedrock-runtime.us-east-1.amazonaws.com" },
    );

    try std.testing.expectEqualStrings("amazon.titan-embed-text-v2:0", model.getModelId());
    try std.testing.expectEqual(@as(usize, 512), model.getMaxEmbeddingsPerCall());
}

test "Titan rejects empty and oversized batches before constructing a request" {
    const Capture = struct {
        calls: usize = 0,
        result: ?embedding.EmbeddingModelV3.EmbedResult = null,
        err: ?anyerror = null,

        fn callback(result: ?embedding.EmbeddingModelV3.EmbedResult, err: ?anyerror, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.result = result;
            self.err = err;
        }
    };
    const allocator = std.testing.allocator;
    var model = BedrockEmbeddingModel.init(allocator, "amazon.titan-embed-text-v2:0", .{ .base_url = "https://bedrock-runtime.us-east-1.amazonaws.com" });

    var empty = Capture{};
    model.doEmbed(&.{}, allocator, Capture.callback, &empty);
    try std.testing.expectEqual(@as(usize, 1), empty.calls);
    try std.testing.expect(empty.result == null);
    try std.testing.expectEqual(@as(?anyerror, error.InvalidInput), empty.err);

    const oversized: [BedrockEmbeddingModel.max_embeddings_per_call + 1][]const u8 = @splat("x");
    var large = Capture{};
    model.doEmbed(&oversized, allocator, Capture.callback, &large);
    try std.testing.expectEqual(@as(usize, 1), large.calls);
    try std.testing.expect(large.result == null);
    try std.testing.expectEqual(@as(?anyerror, error.TooManyEmbeddingValues), large.err);
}

test "Bedrock V3 forwards embedding results and errors" {
    const Capture = struct {
        result: ?embedding.EmbeddingModelV3.EmbedResult = null,

        fn callback(context: ?*anyopaque, result: embedding.EmbeddingModelV3.EmbedResult) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.result = result;
        }
    };
    const allocator = std.testing.allocator;
    var model = BedrockEmbeddingModel.init(allocator, "amazon.titan-embed-text-v2:0", .{ .base_url = "https://bedrock-runtime.us-east-1.amazonaws.com" });
    const api = model.asEmbeddingModel();
    var capture = Capture{};
    api.doEmbed(.{ .values = &.{} }, allocator, Capture.callback, &capture);
    try std.testing.expectEqual(@as(anyerror, error.InvalidInput), capture.result.?.failure);
    api.doEmbed(.{ .values = &.{"hello"} }, allocator, Capture.callback, &capture);
    const vectors = capture.result.?.success.embeddings;
    defer {
        for (vectors) |vector| allocator.free(vector);
        allocator.free(vectors);
    }
    try std.testing.expectEqual(@as(usize, 1), vectors.len);
}

test "embedding batches release partial results on allocation failure" {
    const Batch = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var model = BedrockEmbeddingModel.init(allocator, "cohere.embed-english-v3", .{ .base_url = "https://bedrock-runtime.us-east-1.amazonaws.com" });
            const result = try model.embed(&.{ "one", "two" }, allocator);
            defer {
                for (result.embeddings) |vector| allocator.free(vector);
                allocator.free(result.embeddings);
            }
            try std.testing.expectEqual(@as(usize, 2), result.embeddings.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Batch.run, .{});
}
