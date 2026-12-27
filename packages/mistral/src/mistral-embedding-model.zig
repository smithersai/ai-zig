const std = @import("std");
const embedding = @import("provider").embedding_model;
const shared = @import("provider").shared;

const config_mod = @import("mistral-config.zig");

/// Mistral Embedding Model
pub const MistralEmbeddingModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.MistralConfig,

    /// Maximum embeddings per call
    pub const max_embeddings_per_call: usize = 32;

    /// Supports parallel calls
    pub const supports_parallel_calls: bool = false;

    /// Create a new Mistral embedding model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.MistralConfig,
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
    pub fn getMaxEmbeddingsPerCall(
        self: *const Self,
        callback: *const fn (?*anyopaque, ?u32) void,
        ctx: ?*anyopaque,
    ) void {
        _ = self;
        callback(ctx, @as(u32, max_embeddings_per_call));
    }

    /// Check if parallel calls are supported
    pub fn getSupportsParallelCalls(
        self: *const Self,
        callback: *const fn (?*anyopaque, bool) void,
        ctx: ?*anyopaque,
    ) void {
        _ = self;
        callback(ctx, supports_parallel_calls);
    }

    /// Generate embeddings
    pub fn doEmbed(
        self: *const Self,
        call_options: embedding.EmbeddingModelCallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, embedding.EmbeddingModelV3.EmbedResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const values = call_options.values;
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        // Check max embeddings
        if (values.len > max_embeddings_per_call) {
            callback(callback_context, .{ .failure = error.TooManyEmbeddingValues });
            return;
        }

        // Build URL
        const url = config_mod.buildEmbeddingsUrl(
            request_allocator,
            self.config.base_url,
        ) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Build request body
        var body = std.json.ObjectMap.empty;
        body.put(request_allocator, "model", .{ .string = self.model_id }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        var input = std.json.Array.init(request_allocator);
        for (values) |value| {
            input.append(.{ .string = value }) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }
        body.put(request_allocator, "input", .{ .array = input }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        body.put(request_allocator, "encoding_format", .{ .string = "float" }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        const response_body = self.config.postJson(request_allocator, url, .{ .object = body }, call_options.headers, call_options.error_diagnostic) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        const Response = struct {
            data: []const struct { embedding: []const f32, index: usize },
            usage: ?struct { prompt_tokens: u64 = 0 } = null,
        };
        const response = std.json.parseFromSliceLeaky(Response, result_allocator, response_body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| {
            callback(callback_context, .{ .failure = if (err == error.OutOfMemory) err else error.InvalidResponse });
            return;
        };

        // Each input needs exactly one vector. The slot check below catches
        // missing indices, but extra records could otherwise overwrite a slot.
        if (response.data.len != values.len) {
            callback(callback_context, .{ .failure = error.InvalidResponse });
            return;
        }
        const embeddings = result_allocator.alloc(embedding.EmbeddingModelV3Embedding, values.len) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        @memset(embeddings, &.{});
        for (response.data) |item| {
            if (item.index < embeddings.len) embeddings[item.index] = item.embedding;
        }
        for (embeddings) |vector| {
            if (vector.len > 0) continue;
            callback(callback_context, .{ .failure = error.InvalidResponse });
            return;
        }

        const result = embedding.EmbeddingModelV3.EmbedSuccess{
            .embeddings = embeddings,
            .usage = if (response.usage) |usage| .{ .tokens = usage.prompt_tokens } else null,
            .warnings = &[_]shared.SharedV3Warning{},
        };

        callback(callback_context, .{ .success = result });
    }

    /// Convert to EmbeddingModelV3 interface
    pub fn asEmbeddingModel(self: *Self) embedding.EmbeddingModelV3 {
        return embedding.asEmbeddingModel(Self, self);
    }
};

const EmbedResultLog = struct {
    result: ?embedding.EmbeddingModelV3.EmbedResult = null,

    fn onResult(ctx: ?*anyopaque, result: embedding.EmbeddingModelV3.EmbedResult) void {
        const self: *EmbedResultLog = @ptrCast(@alignCast(ctx.?));
        self.result = result;
    }
};

test "embedding response accepts a permutation but rejects an extra duplicate index" {
    const allocator = std.testing.allocator;
    var mock = @import("provider-utils").MockHttpClient.init(allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"data":[{"index":0,"embedding":[1.0]},{"index":0,"embedding":[2.0]},{"index":1,"embedding":[3.0]}],"usage":{"prompt_tokens":2}}
    });

    var model = MistralEmbeddingModel.init(allocator, "mistral-embed", .{
        .base_url = "https://fixture.invalid/v1",
        .http_client = mock.asInterface(),
    });
    var results = std.heap.ArenaAllocator.init(allocator);
    defer results.deinit();
    var log = EmbedResultLog{};
    model.doEmbed(.{ .values = &.{ "first", "second" } }, results.allocator(), EmbedResultLog.onResult, &log);

    const result = log.result orelse return error.NoResult;
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(error.InvalidResponse, result.failure);

    mock.setResponse(.{ .body =
        \\{"data":[{"index":1,"embedding":[3.0]},{"index":0,"embedding":[1.0]}]}
    });
    log = .{};
    model.doEmbed(.{ .values = &.{ "first", "second" } }, results.allocator(), EmbedResultLog.onResult, &log);
    const reply = switch (log.result orelse return error.NoResult) {
        .success => |value| value,
        .failure => |err| return err,
    };
    try std.testing.expectEqualSlices(f32, &.{1}, reply.embeddings[0]);
    try std.testing.expectEqualSlices(f32, &.{3}, reply.embeddings[1]);
}

test "MistralEmbeddingModel init" {
    const allocator = std.testing.allocator;

    var model = MistralEmbeddingModel.init(
        allocator,
        "mistral-embed",
        .{ .base_url = "https://api.mistral.ai/v1" },
    );

    try std.testing.expectEqualStrings("mistral-embed", model.getModelId());
    try std.testing.expectEqual(MistralEmbeddingModel.max_embeddings_per_call, 32);
}
