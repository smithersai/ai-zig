//! Ask a private corpus: local two-stage retrieval, hosted rerank, cited answer.
const std = @import("std");
const provider_utils = @import("provider-utils");
const index_mod = @import("index.zig");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;
const HttpClient = provider_utils.HttpClient;

pub const max_texts_per_call = 96;

pub const Options = struct {
    http: HttpClient,
    api_key: []const u8,
    base_url: []const u8 = "https://api.cohere.com/v2",
    embed_model: []const u8 = "embed-english-v3.0",
    rerank_model: []const u8 = "rerank-v3.5",
    chat_model: []const u8 = "command-a-03-2025",
    dims: usize = 1024,
    /// Rows rescored with int8 after the binary scan.
    oversample: usize = 1600,
    /// Rows sent to rerank, then to chat.
    rerank_candidates: usize = 50,
    grounding: usize = 5,
};

pub const CallError = error{ Unauthorized, RateLimited, RequestRejected, ProviderUnavailable, ConnectionFailed, InvalidResponse, OutOfMemory };

pub const Engine = struct {
    gpa: Allocator,
    options: Options,
    builder: index_mod.Builder,
    /// Borrowed document texts; index position is the document id.
    texts: std.ArrayList([]const u8) = .empty,
    wire_bytes: usize = 0,

    pub fn init(gpa: Allocator, options: Options) !Engine {
        return .{ .gpa = gpa, .options = options, .builder = try .init(options.dims) };
    }

    pub fn deinit(self: *Engine) void {
        self.builder.deinit(self.gpa);
        self.texts.deinit(self.gpa);
    }

    /// Embeds and indexes `texts`, which must outlive the engine. Batches that
    /// succeeded before a failure stay searchable; `texts.items.len` is the resume point.
    pub fn add(self: *Engine, texts: []const []const u8) !void {
        var at: usize = 0;
        while (at < texts.len) {
            const batch = texts[at..@min(at + max_texts_per_call, texts.len)];
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var body: std.Io.Writer.Allocating = .init(arena);
            try wire.writeEmbedRequest(&body.writer, self.options.embed_model, batch, .search_document);
            const reply = try self.post(arena, "embed", body.written());
            const slots = try self.builder.reserve(self.gpa, batch.len);
            try wire.decodeDocuments(arena, reply, self.options.dims, slots.bits, slots.int8);
            try self.texts.appendSlice(self.gpa, batch);
            self.builder.commit(batch.len);
            at += batch.len;
        }
    }

    pub const Source = struct { id: u32, relevance: f32 };
    pub const Answer = struct {
        text: []const u8,
        citations: []const wire.Citation,
        sources: []const Source,
        search_ns: u64,
    };

    /// Everything in the result is owned by `arena`. `on_text` receives text as it arrives.
    pub fn ask(
        self: *Engine,
        arena: Allocator,
        io: std.Io,
        question: []const u8,
        on_text: ?*const fn (?*anyopaque, []const u8) void,
        ctx: ?*anyopaque,
    ) !Answer {
        const o = self.options;
        if (self.texts.items.len == 0) return error.EmptyCorpus;

        var body: std.Io.Writer.Allocating = .init(arena);
        try wire.writeEmbedRequest(&body.writer, o.embed_model, &.{question}, .search_query);
        const embedded = try self.post(arena, "embed", body.written());
        const query_bits = try arena.alloc(u64, o.dims / 64);
        const query = try arena.alloc(f32, o.dims);
        try wire.decodeQuery(arena, embedded, o.dims, query_bits, query);

        const started = std.Io.Clock.awake.now(io);
        const index = self.builder.view();
        var scratch: index_mod.Index.Scratch = try .init(arena, index.count);
        const hits = try index.search(query_bits, query, o.oversample, &scratch, try arena.alloc(index_mod.Hit, o.rerank_candidates));
        const search_ns: u64 = @intCast(started.untilNow(io, .awake).nanoseconds);

        const candidates = try arena.alloc([]const u8, hits.len);
        for (candidates, hits) |*c, h| c.* = self.texts.items[h.id];
        body = .init(arena);
        try wire.writeRerankRequest(&body.writer, o.rerank_model, question, candidates, @min(o.grounding, hits.len));
        const ranked = try wire.decodeRerank(arena, try self.post(arena, "rerank", body.written()), hits.len, o.grounding);

        const sources = try arena.alloc(Source, ranked.len);
        const documents = try arena.alloc(wire.Document, ranked.len);
        const ids = try arena.alloc([]const u8, ranked.len);
        for (ranked, sources, documents, ids) |r, *s, *d, *id| {
            s.* = .{ .id = hits[r.index].id, .relevance = r.relevance_score };
            id.* = try std.fmt.allocPrint(arena, "d{d}", .{s.id});
            d.* = .{ .id = id.*, .data = .{ .text = candidates[r.index] } };
        }
        body = .init(arena);
        try wire.writeChatRequest(&body.writer, o.chat_model, question, documents);
        var stream: wire.ChatStream = .{ .arena = arena, .sent_ids = ids, .on_text = on_text, .ctx = ctx };
        try self.postStream(arena, "chat", body.written(), &stream);
        try stream.finish();
        return .{ .text = stream.answer.items, .citations = stream.citations.items, .sources = sources, .search_ns = search_ns };
    }

    const Call = struct {
        arena: Allocator,
        status: u16 = 0,
        body: ?[]const u8 = null,
        stream: ?*wire.ChatStream = null,
        failure: ?CallError = null,
        bytes: usize = 0,

        fn onResponse(ctx: ?*anyopaque, r: HttpClient.Response) void {
            const self: *Call = @ptrCast(@alignCast(ctx));
            self.status = r.status_code;
            self.bytes += r.body.len;
            self.body = self.arena.dupe(u8, r.body) catch {
                self.failure = error.OutOfMemory;
                return;
            };
        }
        fn onError(ctx: ?*anyopaque, _: HttpClient.HttpError) void {
            const self: *Call = @ptrCast(@alignCast(ctx));
            self.failure = error.ConnectionFailed;
        }
        fn onHeaders(ctx: ?*anyopaque, status: u16, _: []const HttpClient.Header) void {
            const self: *Call = @ptrCast(@alignCast(ctx));
            self.status = status;
        }
        fn onChunk(ctx: ?*anyopaque, chunk: []const u8) void {
            const self: *Call = @ptrCast(@alignCast(ctx));
            self.bytes += chunk.len;
            if (self.failure != null or self.status < 200 or self.status >= 300) return;
            self.stream.?.feed(chunk) catch |err| {
                self.failure = err;
            };
        }
        fn onComplete(_: ?*anyopaque) void {}

        fn check(self: Call) CallError!void {
            if (self.failure) |e| return e;
            return switch (self.status) {
                200...299 => {},
                401, 403 => error.Unauthorized,
                429 => error.RateLimited,
                500...599 => error.ProviderUnavailable,
                else => error.RequestRejected,
            };
        }
    };

    fn request(self: *Engine, arena: Allocator, path: []const u8, body: []const u8) !HttpClient.Request {
        const headers = try arena.dupe(HttpClient.Header, &.{
            .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.options.api_key}) },
            .{ .name = "content-type", .value = "application/json" },
        });
        return .{
            .method = .POST,
            .url = try std.fmt.allocPrint(arena, "{s}/{s}", .{ self.options.base_url, path }),
            .headers = headers,
            .body = body,
        };
    }

    fn post(self: *Engine, arena: Allocator, path: []const u8, body: []const u8) CallError![]const u8 {
        var call: Call = .{ .arena = arena };
        self.options.http.request(try self.request(arena, path, body), self.gpa, Call.onResponse, Call.onError, &call);
        self.wire_bytes += call.bytes;
        try call.check();
        return call.body orelse error.InvalidResponse;
    }

    fn postStream(self: *Engine, arena: Allocator, path: []const u8, body: []const u8, stream: *wire.ChatStream) CallError!void {
        var call: Call = .{ .arena = arena, .stream = stream };
        self.options.http.requestStreaming(try self.request(arena, path, body), self.gpa, .{
            .on_headers = Call.onHeaders,
            .on_chunk = Call.onChunk,
            .on_complete = Call.onComplete,
            .on_error = Call.onError,
            .ctx = &call,
        });
        self.wire_bytes += call.bytes;
        try call.check();
    }
};

test {
    _ = index_mod;
    _ = wire;
}

test "a rejected batch reports the cause and leaves the index unchanged" {
    const gpa = std.testing.allocator;
    var mock = provider_utils.createMockHttpClient(gpa);
    defer mock.deinit();
    var engine: Engine = try .init(gpa, .{ .http = mock.asInterface(), .api_key = "k", .dims = 64 });
    defer engine.deinit();
    const cases = [_]struct { u16, []const u8, anyerror }{
        .{ 401, "{}", error.Unauthorized },
        .{ 429, "{}", error.RateLimited },
        .{ 503, "{}", error.ProviderUnavailable },
        .{ 400, "{}", error.RequestRejected },
        .{ 200, "{\"embeddings\":{}}", error.InvalidResponse },
    };
    for (cases) |c| {
        mock.setResponse(.{ .status_code = c[0], .body = c[1] });
        try std.testing.expectError(c[2], engine.add(&.{"text"}));
        try std.testing.expectEqual(0, engine.builder.view().count);
        try std.testing.expectEqual(0, engine.texts.items.len);
    }
}
