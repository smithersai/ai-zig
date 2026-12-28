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
    pub const max_embeddings_per_call: usize = 96;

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
        if (std.mem.startsWith(u8, self.model_id, "amazon.titan-embed-text-")) return 1;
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
        const result = self.embed(.{ .values = values }, result_allocator) catch |err| {
            callback(null, err, callback_context);
            return;
        };
        callback(.{ .success = result }, null, callback_context);
    }

    fn embed(self: *Self, options: embedding.EmbeddingModelCallOptions, result_allocator: std.mem.Allocator) !embedding.EmbeddingModelV3.EmbedSuccess {
        const utils = @import("provider-utils");
        const values = options.values;
        if (values.len == 0) return error.InvalidInput;
        if (values.len > self.getMaxEmbeddingsPerCall()) return error.TooManyEmbeddingValues;
        const client = self.config.http_client orelse return error.NoHttpClient;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const req = arena.allocator();
        var headers = std.StringHashMap([]const u8).init(req);
        try headers.put("Content-Type", "application/json");
        if (self.config.headers_fn) |get| {
            try utils.mergeHeaders(&headers, try get(&self.config, req));
        }
        if (options.headers) |extra| try utils.mergeHeaders(&headers, extra);
        const url = try config_mod.buildInvokeModelUrl(req, self.config.base_url, self.model_id);
        const titan = std.mem.startsWith(u8, self.model_id, "amazon.titan-embed-text-");
        const body = if (titan)
            try std.json.Stringify.valueAlloc(req, .{ .inputText = values[0] }, .{})
        else if (std.mem.startsWith(u8, self.model_id, "cohere.embed-") and std.mem.indexOf(u8, self.model_id, "-v3") != null)
            try std.json.Stringify.valueAlloc(req, .{ .texts = values, .input_type = "search_document" }, .{})
        else
            return error.UnsupportedEmbeddingModel;
        const raw = try utils.postForBody(client, url, headers, body, req, self.config.provider, options.error_diagnostic);
        if (titan) {
            const Response = struct { embedding: []const f32, inputTextTokenCount: ?u64 = null };
            const response = std.json.parseFromSliceLeaky(Response, req, raw, .{ .ignore_unknown_fields = true }) catch |err| {
                return if (err == error.OutOfMemory) err else error.InvalidResponse;
            };
            return utils.copyEmbeddings(result_allocator, values.len, &.{response.embedding}, response.inputTextTokenCount);
        }
        const Response = struct { embeddings: []const []const f32 };
        const response = std.json.parseFromSliceLeaky(Response, req, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            return if (err == error.OutOfMemory) err else error.InvalidResponse;
        };
        return utils.copyEmbeddings(result_allocator, values.len, response.embeddings, null);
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
        const result = self.embed(options, result_allocator) catch |err| {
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

    fn getMaxEmbeddingsPerCallVtable(impl: *anyopaque, callback: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        callback(ctx, @intCast(self.getMaxEmbeddingsPerCall()));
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
    try std.testing.expectEqual(@as(usize, 1), model.getMaxEmbeddingsPerCall());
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
    api.doEmbed(.{ .values = &.{ "one", "two" } }, allocator, Capture.callback, &capture);
    try std.testing.expectEqual(@as(anyerror, error.TooManyEmbeddingValues), capture.result.?.failure);
    var mock = @import("provider-utils").MockHttpClient.init(allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"embedding":[0.5]}
    });
    model.config.http_client = mock.asInterface();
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
            var mock = @import("provider-utils").MockHttpClient.init(std.testing.allocator);
            defer mock.deinit();
            mock.setResponse(.{ .body =
                \\{"embeddings":[[0.5],[1.5]]}
            });
            model.config.http_client = mock.asInterface();
            const result = try model.embed(.{ .values = &.{ "one", "two" } }, allocator);
            defer {
                for (result.embeddings) |vector| allocator.free(vector);
                allocator.free(result.embeddings);
            }
            try std.testing.expectEqual(@as(usize, 2), result.embeddings.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Batch.run, .{});
}

test "Bedrock embedding submits the requested text, owns the vector and rejects incomplete responses" {
    const Capture = struct {
        fn save(ctx: ?*anyopaque, result: embedding.EmbeddingModelV3.EmbedResult) void {
            const dest: *?embedding.EmbeddingModelV3.EmbedResult = @ptrCast(@alignCast(ctx.?));
            dest.* = result;
        }
    };
    const alloc = std.testing.allocator;
    var mock = @import("provider-utils").MockHttpClient.init(alloc);
    defer mock.deinit();
    var model = BedrockEmbeddingModel.init(alloc, "amazon.titan-embed-text-v2:0", .{
        .base_url = "https://fixture.invalid",
        .http_client = mock.asInterface(),
    });
    const api = model.asEmbeddingModel();
    const opts: embedding.EmbeddingModelCallOptions = .{ .values = &.{"hello"} };
    var reply: ?embedding.EmbeddingModelV3.EmbedResult = null;
    mock.setResponse(.{ .body =
        \\{"embedding":[0.25,0.75],"inputTextTokenCount":7}
    });
    api.doEmbed(opts, alloc, Capture.save, &reply);
    const value = switch (reply.?) {
        .success => |result| result,
        .failure => |err| return err,
    };
    defer {
        for (value.embeddings) |vector| alloc.free(vector);
        alloc.free(value.embeddings);
    }
    try std.testing.expectEqual(1, mock.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, mock.lastRequest().?.body.?, "\"inputText\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.lastRequest().?.body.?, "\"hello\"") != null);
    try std.testing.expectEqualSlices(f32, &.{ 0.25, 0.75 }, value.embeddings[0]);
    try std.testing.expectEqual(7, value.usage.?.tokens);
    mock.setResponse(.{ .body = "{}" });
    api.doEmbed(opts, alloc, Capture.save, &reply);
    try std.testing.expectEqual(@as(anyerror, error.InvalidResponse), reply.?.failure);
    mock.setResponse(.{ .status_code = 429 });
    api.doEmbed(opts, alloc, Capture.save, &reply);
    try std.testing.expectEqual(@as(anyerror, error.ApiCallError), reply.?.failure);
    model.config.http_client = null;
    api.doEmbed(opts, alloc, Capture.save, &reply);
    try std.testing.expectEqual(@as(anyerror, error.NoHttpClient), reply.?.failure);
}
