const std = @import("std");
const provider_utils = @import("provider-utils");

const config_mod = @import("cohere-config.zig");
const options_mod = @import("cohere-options.zig");

/// Cohere Reranking Model
pub const CohereRerankingModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.CohereConfig,
    options: options_mod.CohereRerankingOptions,

    /// Create a new Cohere reranking model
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
        options: options_mod.CohereRerankingOptions,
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

    /// Reranking result for a single document
    pub const RerankResult = struct {
        index: usize,
        relevance_score: f32,
    };

    /// Rerank documents
    pub fn doRerank(
        self: *Self,
        query: []const u8,
        documents: []const []const u8,
        top_n: ?usize,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?[]RerankResult, ?anyerror, ?*anyopaque) void,
        callback_context: ?*anyopaque,
    ) void {
        const results = self.rerank(query, documents, top_n, result_allocator) catch |err| {
            callback(null, err, callback_context);
            return;
        };
        callback(results, null, callback_context);
    }

    fn rerank(
        self: *Self,
        query: []const u8,
        documents: []const []const u8,
        top_n: ?usize,
        result_allocator: std.mem.Allocator,
    ) ![]RerankResult {
        const count = @min(top_n orelse documents.len, documents.len);
        if (count == 0) return result_allocator.alloc(RerankResult, 0);

        const client = self.config.http_client orelse return error.NoHttpClient;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const url = try config_mod.buildRerankUrl(allocator, self.config.base_url);
        var headers = if (self.config.headers_fn) |get| try get(&self.config, allocator) else std.StringHashMap([]const u8).init(allocator);
        if (self.config.headers_fn == null) {
            try headers.put("Content-Type", "application/json");
            if (self.config.api_key) |key| try headers.put("Authorization", try std.fmt.allocPrint(allocator, "Bearer {s}", .{key}));
        }
        if (self.config.headers) |extra| try provider_utils.mergeHeaders(&headers, extra);

        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .model = self.model_id,
            .query = query,
            .documents = documents,
            .top_n = if (top_n != null) count else null,
            .max_tokens_per_doc = self.options.max_tokens_per_doc,
            .priority = self.options.priority,
        }, .{ .emit_null_optional_fields = false });
        const bytes = try provider_utils.postForBody(client, url, headers, body, allocator, self.config.provider, null);
        const Response = struct { results: []const RerankResult };
        const response = std.json.parseFromSliceLeaky(Response, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        if (response.results.len != count) return error.InvalidResponse;
        const seen = try allocator.alloc(bool, documents.len);
        @memset(seen, false);
        for (response.results) |result| {
            if (result.index >= documents.len or seen[result.index] or !std.math.isFinite(result.relevance_score)) {
                return error.InvalidResponse;
            }
            seen[result.index] = true;
        }
        return result_allocator.dupe(RerankResult, response.results);
    }
};

test "CohereRerankingModel init" {
    const allocator = std.testing.allocator;

    var model = CohereRerankingModel.init(
        allocator,
        "rerank-v3.5",
        .{ .base_url = "https://api.cohere.com/v2" },
    );

    try std.testing.expectEqualStrings("rerank-v3.5", model.getModelId());
}

test "doRerank returns at most one result per submitted document" {
    const Capture = struct {
        results: ?[]CohereRerankingModel.RerankResult = null,
        err: ?anyerror = null,

        fn callback(results: ?[]CohereRerankingModel.RerankResult, err: ?anyerror, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.results = results;
            self.err = err;
        }
    };
    const allocator = std.testing.allocator;
    var mock = provider_utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    var provider = @import("cohere-provider.zig").createCohereWithSettings(allocator, .{
        .base_url = "https://fixture.invalid/v2",
        .api_key = "fixture",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var model = provider.rerankingModel("rerank-v3.5");
    model.options = .{ .max_tokens_per_doc = 128, .priority = 5 };
    const three =
        \\{"results":[{"index":2,"relevance_score":0.91},{"index":1,"relevance_score":0.47},{"index":0,"relevance_score":0.15}],"meta":{}}
    ;
    const two =
        \\{"results":[{"index":2,"relevance_score":0.91},{"index":1,"relevance_score":0.47}]}
    ;
    const documents = [_][]const u8{ "first", "second", "third" };
    const Case = struct { count: usize, limit: ?usize, expected: usize };
    for ([_]Case{
        .{ .count = 3, .limit = 5, .expected = 3 },
        .{ .count = 3, .limit = 2, .expected = 2 },
        .{ .count = 3, .limit = null, .expected = 3 },
        .{ .count = 3, .limit = 0, .expected = 0 },
        .{ .count = 0, .limit = 5, .expected = 0 },
    }) |case| {
        mock.setResponse(.{ .body = if (case.expected == 2) two else three });
        const before = mock.requestCount();
        var capture = Capture{};
        model.doRerank("query", documents[0..case.count], case.limit, allocator, Capture.callback, &capture);
        if (capture.err) |err| return err;
        const results = capture.results orelse return error.MissingResults;
        defer allocator.free(results);
        try std.testing.expectEqual(case.expected, results.len);
        if (case.expected == 0) {
            try std.testing.expectEqual(before, mock.requestCount());
            continue;
        }
        try std.testing.expectEqual(before + 1, mock.requestCount());
        for (results, 0..) |result, index| try std.testing.expectEqual(case.count - 1 - index, result.index);
        try std.testing.expectEqual(@as(f32, 0.91), results[0].relevance_score);
        const sent = mock.lastRequest().?;
        try std.testing.expectEqualStrings("https://fixture.invalid/v2/rerank", sent.url);
        try std.testing.expectEqualStrings("Bearer fixture", sent.header("Authorization").?);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, sent.body.?, .{});
        defer parsed.deinit();
        const body = parsed.value.object;
        try std.testing.expectEqualStrings("rerank-v3.5", body.get("model").?.string);
        try std.testing.expectEqualStrings("query", body.get("query").?.string);
        try std.testing.expectEqualStrings("third", body.get("documents").?.array.items[2].string);
        try std.testing.expectEqual(128, body.get("max_tokens_per_doc").?.integer);
        try std.testing.expectEqual(5, body.get("priority").?.integer);
        if (case.limit != null) {
            try std.testing.expectEqual(@as(i64, @intCast(case.expected)), body.get("top_n").?.integer);
        } else try std.testing.expect(body.get("top_n") == null);
    }
}

test "rerank rejects missing, invalid and duplicate results and propagates transport errors" {
    const allocator = std.testing.allocator;
    var mock = provider_utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    var model = CohereRerankingModel.init(allocator, "fixture", .{ .base_url = "https://fixture.invalid", .http_client = mock.asInterface() });
    const documents = [_][]const u8{ "first", "second" };
    for ([_][]const u8{
        "{}",
        \\{"results":[]}
        ,
        \\{"results":[{"index":0,"relevance_score":0.5},{"index":2,"relevance_score":0.4}]}
        ,
        \\{"results":[{"index":0,"relevance_score":0.5},{"index":0,"relevance_score":0.4}]}
        ,
    }) |body| {
        mock.setResponse(.{ .body = body });
        try std.testing.expectError(error.InvalidResponse, model.rerank("query", &documents, null, allocator));
    }
    mock.setResponse(.{ .status_code = 429 });
    try std.testing.expectError(error.ApiCallError, model.rerank("query", &documents, null, allocator));
    model.config.http_client = null;
    try std.testing.expectError(error.NoHttpClient, model.rerank("query", &documents, null, allocator));
}
