const std = @import("std");
const embedding = @import("provider").embedding_model;

const config_mod = @import("cohere-config.zig");
const options_mod = @import("cohere-options.zig");

/// Cohere Embedding Model
pub const CohereEmbeddingModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.CohereConfig,
    options: options_mod.CohereEmbeddingOptions,

    /// Maximum embeddings per call
    pub const max_embeddings_per_call: usize = 96;

    /// Supports parallel calls
    pub const supports_parallel_calls: bool = true;

    /// Create a new Cohere embedding model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.CohereConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
            .config = config,
            .options = .{},
        };
    }

    /// Create with options
    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.CohereConfig,
        options: options_mod.CohereEmbeddingOptions,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
            .config = config,
            .options = options,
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
        } else {
            if (self.config.api_key) |key| try headers.put("Authorization", try std.fmt.allocPrint(req, "Bearer {s}", .{key}));
            if (self.config.headers) |extra| try utils.mergeHeaders(&headers, extra);
        }
        if (options.headers) |extra| try utils.mergeHeaders(&headers, extra);
        const url = try config_mod.buildEmbedUrl(req, self.config.base_url);
        const body = try std.json.Stringify.valueAlloc(req, .{
            .model = self.model_id,
            .texts = values,
            .input_type = (self.options.input_type orelse options_mod.EmbeddingInputType.search_query).toString(),
            .embedding_types = [_][]const u8{"float"},
            .truncate = if (self.options.truncate) |t| t.toString() else @as(?[]const u8, null),
        }, .{ .emit_null_optional_fields = false });
        const raw = try utils.postForBody(client, url, headers, body, req, self.config.provider, options.error_diagnostic);
        const Response = struct {
            embeddings: struct { float: []const []const f32 },
            meta: ?struct { billed_units: ?struct { input_tokens: ?u64 = null } = null } = null,
        };
        const response = std.json.parseFromSliceLeaky(Response, req, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            return if (err == error.OutOfMemory) err else error.InvalidResponse;
        };
        const units = if (response.meta) |meta| meta.billed_units else null;
        return utils.copyEmbeddings(result_allocator, values.len, response.embeddings.float, if (units) |u| u.input_tokens else null);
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

test "CohereEmbeddingModel init" {
    const allocator = std.testing.allocator;

    var model = CohereEmbeddingModel.init(
        allocator,
        "embed-english-v3.0",
        .{ .base_url = "https://api.cohere.com/v2" },
    );

    try std.testing.expectEqualStrings("embed-english-v3.0", model.getModelId());
    try std.testing.expectEqual(@as(usize, 96), model.getMaxEmbeddingsPerCall());
}

test "Cohere embedding submits the requested text, owns the vector and rejects incomplete responses" {
    const Capture = struct {
        fn save(ctx: ?*anyopaque, result: embedding.EmbeddingModelV3.EmbedResult) void {
            const dest: *?embedding.EmbeddingModelV3.EmbedResult = @ptrCast(@alignCast(ctx.?));
            dest.* = result;
        }
    };
    const alloc = std.testing.allocator;
    var mock = @import("provider-utils").MockHttpClient.init(alloc);
    defer mock.deinit();
    var model = CohereEmbeddingModel.init(alloc, "embed-english-v3.0", .{
        .base_url = "https://fixture.invalid",
        .http_client = mock.asInterface(),
    });
    const api = model.asEmbeddingModel();
    const opts: embedding.EmbeddingModelCallOptions = .{ .values = &.{"hello"} };
    var reply: ?embedding.EmbeddingModelV3.EmbedResult = null;
    mock.setResponse(.{ .body =
        \\{"embeddings":{"float":[[0.25,0.75]]},"meta":{"billed_units":{"input_tokens":7}}}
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
    try std.testing.expect(std.mem.indexOf(u8, mock.lastRequest().?.body.?, "\"texts\"") != null);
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
