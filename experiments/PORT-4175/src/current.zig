//! Today's design, repaired just enough to run, as the comparison baseline.
//!
//! `google-vertex` cannot be the baseline itself: its `doEmbed` does not
//! compile (see `zig build probe`) and it never sends a credential. This model
//! keeps its design (a JSON tree per request, one `StdHttpClient` call, the
//! package's response type) and drives it with the SDK's real `ai.embedMany`.
//! It adds the credential and turns a non-200 status into an error.
const std = @import("std");
const provider = @import("provider");
const utils = @import("provider-utils");
const vertex = @import("google-vertex");
const EmbedResult = provider.EmbeddingModelV3.EmbedResult;

pub const Model = struct {
    allocator: std.mem.Allocator,
    url: []const u8,
    model_id: []const u8,
    dim: u32,
    authorization: ?[]const u8,
    http_client: utils.HttpClient,
    /// The package claims 2048 here; Vertex refuses more than 250.
    max_per_call: u32 = 250,

    pub fn getProvider(_: *const Model) []const u8 {
        return "google.vertex.embedding";
    }

    pub fn getModelId(m: *const Model) []const u8 {
        return m.model_id;
    }

    pub fn getMaxEmbeddingsPerCall(m: *const Model, cb: *const fn (?*anyopaque, ?u32) void, ctx: ?*anyopaque) void {
        cb(ctx, m.max_per_call);
    }

    pub fn getSupportsParallelCalls(_: *const Model, cb: *const fn (?*anyopaque, bool) void, ctx: ?*anyopaque) void {
        cb(ctx, true);
    }

    pub fn doEmbed(
        m: *const Model,
        options: provider.EmbeddingModelCallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, EmbedResult) void,
        ctx: ?*anyopaque,
    ) void {
        const result: EmbedResult = if (m.embed(options.values, result_allocator)) |ok|
            .{ .success = ok }
        else |err|
            .{ .failure = err };
        callback(ctx, result);
    }

    const Call = struct {
        result_allocator: std.mem.Allocator,
        arena: std.mem.Allocator,
        out: anyerror!provider.EmbeddingModelV3.EmbedSuccess = error.NoResponse,

        fn onResponse(ptr: ?*anyopaque, response: utils.HttpResponse) void {
            const c: *Call = @ptrCast(@alignCast(ptr.?));
            // Parse here: StdHttpClient frees the body when this returns.
            c.out = c.parse(response);
        }

        fn onError(ptr: ?*anyopaque, _: utils.HttpError) void {
            const c: *Call = @ptrCast(@alignCast(ptr.?));
            c.out = error.HttpRequestFailed;
        }

        fn parse(c: *Call, response: utils.HttpResponse) !provider.EmbeddingModelV3.EmbedSuccess {
            if (!response.isSuccess()) return error.HttpStatus;
            const parsed = try vertex.VertexPredictEmbeddingResponse.fromJson(c.arena, response.body);
            const predictions = parsed.value.predictions orelse return error.InvalidResponse;
            const list = try c.result_allocator.alloc([]const f32, predictions.len);
            var tokens: u64 = 0;
            for (predictions, list) |p, *slot| {
                const emb = p.embeddings orelse return error.InvalidResponse;
                slot.* = try c.result_allocator.dupe(f32, emb.values orelse return error.InvalidResponse);
                if (emb.statistics) |s| tokens += s.token_count orelse 0;
            }
            return .{ .embeddings = list, .usage = .{ .tokens = tokens } };
        }
    };

    fn embed(m: *const Model, values: []const []const u8, result_allocator: std.mem.Allocator) !provider.EmbeddingModelV3.EmbedSuccess {
        var arena_state: std.heap.ArenaAllocator = .init(m.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var instances: std.json.Array = .init(arena);
        for (values) |v| {
            var instance: std.json.ObjectMap = .empty;
            try instance.put(arena, "content", .{ .string = v });
            try instance.put(arena, "task_type", .{ .string = "RETRIEVAL_DOCUMENT" });
            try instances.append(.{ .object = instance });
        }
        var parameters: std.json.ObjectMap = .empty;
        try parameters.put(arena, "outputDimensionality", .{ .integer = m.dim });
        var root: std.json.ObjectMap = .empty;
        try root.put(arena, "instances", .{ .array = instances });
        try root.put(arena, "parameters", .{ .object = parameters });
        const body = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});

        var headers: [2]utils.HttpHeader = .{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = m.authorization orelse "" },
        };
        var call: Call = .{ .result_allocator = result_allocator, .arena = arena };
        m.http_client.request(.{
            .method = .POST,
            .url = m.url,
            .headers = headers[0..if (m.authorization == null) 1 else 2],
            .body = body,
        }, arena, Call.onResponse, Call.onError, &call);
        return call.out;
    }
};
