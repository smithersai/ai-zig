//! Embeds a whole corpus through Vertex `:predict` into a `Store`.
//!
//! Workers pull batches of pending rows, stream each response straight into a
//! private slab, and commit the slab only once the response proved complete.
//! Peak memory is therefore `workers * batch * dim * 4` bytes plus a few fixed
//! buffers per worker, whatever the corpus size.
//!
//! What each failure means for the run:
//!   429                  slow every worker down, try again
//!   408, 5xx, transport  try again with jittered backoff, up to a limit
//!   malformed body       the same; no part of it is kept
//!   401                  fetch a new token once for all workers, try again
//!   400, 413             halve the batch until the refused document is alone; it
//!                        counts as bad once a later request succeeds
//!   any other status     stop; everything committed so far is kept
const std = @import("std");
const vertex = @import("google-vertex");
const store_mod = @import("store.zig");
const stream_parser = @import("stream_parser.zig");
const Io = std.Io;
const Store = store_mod.Store;
const Status = store_mod.Status;
const RowInfo = stream_parser.RowInfo;

/// Documents, one per line of a UTF-8 buffer.
pub const Corpus = struct {
    text: []const u8,
    /// `starts[i]..starts[i + 1] - 1` is document i, without its newline.
    starts: []const u64,

    pub fn init(gpa: std.mem.Allocator, text: []const u8) !Corpus {
        const has_tail = text.len > 0 and text[text.len - 1] != '\n';
        const n = std.mem.countScalar(u8, text, '\n') + @intFromBool(has_tail);
        if (n > std.math.maxInt(u32)) return error.TooManyDocuments;
        const starts = try gpa.alloc(u64, n + 1);
        starts[0] = 0;
        var at: usize = 0;
        for (starts[1..]) |*s| {
            at = (std.mem.findScalarPos(u8, text, at, '\n') orelse text.len) + 1;
            s.* = at;
        }
        return .{ .text = text, .starts = starts };
    }

    pub fn deinit(c: Corpus, gpa: std.mem.Allocator) void {
        gpa.free(c.starts);
    }

    pub fn len(c: Corpus) usize {
        return c.starts.len - 1;
    }

    pub fn doc(c: Corpus, i: usize) []const u8 {
        return std.mem.trimEnd(u8, c.text[c.starts[i] .. c.starts[i + 1] - 1], "\r");
    }
};

pub const Credential = union(enum) {
    none,
    /// Express mode; sent as `x-goog-api-key`.
    api_key: []const u8,
    /// Sent as a bearer token. `fetch` writes a current token into the buffer.
    /// It runs once at the start and again whenever the service answers 401,
    /// so a run can outlive any single access token.
    token: struct {
        ctx: ?*anyopaque = null,
        fetch: *const fn (ctx: ?*anyopaque, buf: []u8) anyerror![]const u8,
    },
};

pub const Options = struct {
    /// `.../publishers/google`, as `google-vertex` builds it.
    base_url: []const u8,
    model: []const u8,
    dim: u32,
    task_type: ?[]const u8 = "RETRIEVAL_DOCUMENT",
    auto_truncate: bool = true,
    credential: Credential = .none,
    workers: u16 = 32,
    /// Vertex accepts 250 texts per request for the text-embedding models and
    /// a single one for gemini-embedding-001.
    max_instances: u16 = 250,
    /// Stands in for the 20,000-token request limit. Guessing high costs a
    /// refused request and a split, not a failed run.
    max_request_text: usize = 60_000,
    max_attempts: u16 = 8,
    backoff_ms: u32 = 200,
    backoff_cap_ms: u32 = 20_000,
    /// Covers one request once it is connected.
    request_timeout_ms: u32 = 120_000,
    /// Stop when nothing has been embedded for this long.
    no_progress_ms: u32 = 600_000,
    /// `dom` buffers the body and uses the package's own response type. It
    /// exists to separate the effect of streaming from that of the engine.
    decoder: enum { stream, dom } = .stream,
};

pub const Report = struct {
    rows: usize = 0,
    done: usize = 0,
    truncated: usize = 0,
    rejected: usize = 0,
    pending: usize = 0,
    requests: u64 = 0,
    throttled: u64 = 0,
    retried: u64 = 0,
    timeouts: u64 = 0,
    token_refreshes: u64 = 0,
    /// Input tokens the service reported for the vectors kept by this run.
    tokens: u64 = 0,
};

const max_token = 8192;

/// A lone document the service refused. That may be the document's fault, or a
/// wrong model or an expired key, so the verdict waits for a request that was
/// sent afterwards and succeeded.
const Refusal = struct { row: u32, at_ms: i64 };

const Engine = struct {
    io: Io,
    gpa: std.mem.Allocator,
    corpus: Corpus,
    store: *Store,
    options: Options,
    uri: std.Uri,
    client: std.http.Client,

    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    // Guarded by `mutex`.
    cursor: usize = 0,
    in_flight: u32 = 0,
    limit: f32,
    last_cut_ms: i64 = 0,
    pause_until_ms: i64 = 0,
    last_progress_ms: i64,
    proven: bool,
    held: [64]Refusal = undefined,
    held_len: usize = 0,
    token_buf: [max_token]u8 = undefined,
    token: []const u8 = "",
    token_generation: u32 = 0,
    report: Report = .{},
    failure: ?anyerror = null,
    detail_buf: [512]u8 = undefined,
    detail: []const u8 = "",

    stopping: std.atomic.Value(bool) = .init(false),

    fn nowMs(e: *Engine) i64 {
        return Io.Clock.awake.now(e.io).toMilliseconds();
    }

    fn sleepMs(e: *Engine, ms: i64) void {
        var left = ms;
        while (left > 0 and !e.stopping.load(.acquire)) : (left -= 50)
            e.io.sleep(.fromMilliseconds(@min(left, 50)), .awake) catch return;
    }

    fn lock(e: *Engine) void {
        e.mutex.lockUncancelable(e.io);
    }

    fn unlock(e: *Engine) void {
        e.mutex.unlock(e.io);
    }

    /// Records the first fatal error and tells every worker to stop. Requests
    /// already sent are finished and kept: they have been paid for.
    fn fail(e: *Engine, err: anyerror, detail: []const u8) void {
        e.lock();
        defer e.unlock();
        e.failLocked(err, detail);
    }

    fn failLocked(e: *Engine, err: anyerror, detail: []const u8) void {
        if (e.failure == null) {
            e.failure = err;
            const n = @min(detail.len, e.detail_buf.len);
            @memcpy(e.detail_buf[0..n], detail[0..n]);
            e.detail = e.detail_buf[0..n];
        }
        e.stopping.store(true, .release);
        e.wake.broadcast(e.io);
    }

    /// Fills `rows` with the next pending documents that fit one request.
    fn nextBatch(e: *Engine, rows: []u32) ![]u32 {
        e.lock();
        defer e.unlock();
        var n: usize = 0;
        var text: usize = 0;
        while (e.cursor < e.corpus.len() and n < rows.len) : (e.cursor += 1) {
            if (e.store.status[e.cursor] != .pending) continue;
            const doc = e.corpus.doc(e.cursor);
            const row: u32 = @intCast(e.cursor);
            if (std.mem.trim(u8, doc, " \t").len == 0 or !std.unicode.utf8ValidateSlice(doc)) {
                try e.store.mark(&.{row}, &.{.rejected});
                continue;
            }
            if (n > 0 and text + doc.len > e.options.max_request_text) break;
            rows[n] = row;
            n += 1;
            text += doc.len;
        }
        return rows[0..n];
    }

    /// Waits for a slot. Returns the time the slot was granted, or null when
    /// the run is stopping.
    fn enter(e: *Engine) ?i64 {
        while (true) {
            e.lock();
            while (!e.stopping.load(.acquire) and @as(f32, @floatFromInt(e.in_flight)) >= @floor(e.limit))
                e.wake.waitUncancelable(e.io, &e.mutex);
            const now = e.nowMs();
            const wait = e.pause_until_ms - now;
            if (wait <= 0 and !e.stopping.load(.acquire)) {
                e.in_flight += 1;
                e.report.requests += 1;
                e.unlock();
                return now;
            }
            e.unlock();
            if (e.stopping.load(.acquire)) return null;
            e.sleepMs(wait);
        }
    }

    fn leave(e: *Engine, entered_ms: i64, outcome: Outcome) void {
        e.lock();
        defer e.unlock();
        e.in_flight -= 1;
        const now = e.nowMs();
        switch (outcome) {
            .ok => {
                e.limit = @min(e.limit + 1 / e.limit, @as(f32, @floatFromInt(e.options.workers)));
                e.last_progress_ms = now;
                e.proven = true;
                e.confirmRefusals(entered_ms) catch |err| e.failLocked(err, "writing the output");
            },
            .throttled => |retry_after_ms| {
                e.report.throttled += 1;
                // Requests sent before the last cut say nothing about the new rate.
                if (entered_ms >= e.last_cut_ms) {
                    e.limit = @max(1, e.limit * 0.7);
                    e.last_cut_ms = now;
                }
                e.pause_until_ms = @max(e.pause_until_ms, now + retry_after_ms);
            },
            .transient => e.report.retried += 1,
            else => {},
        }
        e.wake.broadcast(e.io);
    }

    fn copyToken(e: *Engine, buf: []u8) struct { []const u8, u32 } {
        e.lock();
        defer e.unlock();
        @memcpy(buf[0..e.token.len], e.token);
        return .{ buf[0..e.token.len], e.token_generation };
    }

    /// Replaces the token unless another worker already did since `generation`.
    fn refreshToken(e: *Engine, generation: u32) !void {
        e.lock();
        defer e.unlock();
        if (generation != e.token_generation) return;
        e.token = try e.options.credential.token.fetch(e.options.credential.token.ctx, &e.token_buf);
        if (e.token.len == 0 or std.mem.findAny(u8, e.token, "\r\n") != null) return error.InvalidToken;
        e.token_generation += 1;
        if (e.token_generation > 1) e.report.token_refreshes += 1;
    }

    fn refuse(e: *Engine, row: u32, detail: []const u8) void {
        e.lock();
        defer e.unlock();
        if (e.held_len == e.held.len) return e.failLocked(error.EveryRequestRefused, detail);
        e.held[e.held_len] = .{ .row = row, .at_ms = e.nowMs() };
        e.held_len += 1;
    }

    /// A request sent at `sent_ms` succeeded: earlier refusals were deserved.
    fn confirmRefusals(e: *Engine, sent_ms: i64) !void {
        var kept: usize = 0;
        for (e.held[0..e.held_len]) |r| {
            if (r.at_ms <= sent_ms) {
                try e.store.mark(&.{r.row}, &.{.rejected});
            } else {
                e.held[kept] = r;
                kept += 1;
            }
        }
        e.held_len = kept;
    }
};

const Outcome = union(enum) {
    ok,
    throttled: i64,
    transient,
    unauthorized: u32,
    refused,
    fatal: anyerror,
};

const Worker = struct {
    e: *Engine,
    rng: std.Random.DefaultPrng,
    rows: []u32,
    slab: []f32,
    infos: []RowInfo,
    statuses: []Status,
    body: Io.Writer.Allocating,
    transfer: []u8,
    raw: Io.Writer.Allocating,
    dom: std.heap.ArenaAllocator,
    detail_buf: [512]u8 = undefined,
    detail: []const u8 = "",

    /// The connection to break at `deadline_ms`, for the watchdog.
    watch: Io.Mutex = .init,
    stream: ?Io.net.Stream = null,
    deadline_ms: i64 = 0,

    fn init(e: *Engine, arena: std.mem.Allocator, seed: u64) !Worker {
        const n = e.options.max_instances;
        return .{
            .e = e,
            .rng = .init(seed),
            .rows = try arena.alloc(u32, n),
            .slab = try arena.alloc(f32, @as(usize, n) * e.options.dim),
            .infos = try arena.alloc(RowInfo, n),
            .statuses = try arena.alloc(Status, n),
            .body = .init(e.gpa),
            .transfer = try arena.alloc(u8, 64 * 1024),
            .raw = .init(e.gpa),
            .dom = .init(e.gpa),
        };
    }

    fn deinit(w: *Worker) void {
        w.body.deinit();
        w.raw.deinit();
        w.dom.deinit();
    }

    fn run(w: *Worker) void {
        while (!w.e.stopping.load(.acquire)) {
            const rows = w.e.nextBatch(w.rows) catch |err| return w.e.fail(err, "writing the output");
            if (rows.len == 0) return;
            w.embed(rows) catch |err| return w.e.fail(err, w.detail);
        }
    }

    /// Embeds the good document in `rows[0]` again. If that is refused too, the
    /// service refuses everything and the held refusals prove nothing.
    fn runCanary(w: *Worker) void {
        const row = w.rows[0];
        w.embed(w.rows[0..1]) catch |err| return w.e.fail(err, w.detail);
        for (w.e.held[0..w.e.held_len]) |r| if (r.row == row) return w.e.fail(error.EveryRequestRefused, w.detail);
    }

    /// Embeds `rows`, or leaves them pending when attempts run out.
    fn embed(w: *Worker, rows: []const u32) anyerror!void {
        const e = w.e;
        var attempt: u16 = 0;
        while (true) {
            const entered = e.enter() orelse return;
            const outcome = w.request(rows);
            e.leave(entered, outcome);
            switch (outcome) {
                .ok => return w.commit(rows),
                .fatal => |err| return err,
                .refused => {
                    if (rows.len == 1) return e.refuse(rows[0], w.detail);
                    try w.embed(rows[0 .. rows.len / 2]);
                    return w.embed(rows[rows.len / 2 ..]);
                },
                .throttled => |ms| {
                    if (ms == 0) w.backoff(1);
                    continue; // patience is bounded by no_progress_ms instead
                },
                .unauthorized => |generation| {
                    try e.refreshToken(generation);
                    attempt += 1;
                    if (attempt == e.options.max_attempts) return error.Unauthorized;
                    if (attempt > 1) w.backoff(attempt);
                },
                .transient => {
                    attempt += 1;
                    if (attempt == e.options.max_attempts) return;
                    w.backoff(attempt);
                },
            }
        }
    }

    fn backoff(w: *Worker, attempt: u16) void {
        const o = w.e.options;
        const top = @min(@as(u64, o.backoff_ms) << @min(attempt - 1, 16), o.backoff_cap_ms);
        w.e.sleepMs(@intCast(w.rng.random().intRangeAtMost(u64, top / 2, top)));
    }

    fn commit(w: *Worker, rows: []const u32) !void {
        var tokens: u64 = 0;
        for (w.infos[0..rows.len], w.statuses[0..rows.len]) |info, *st| {
            tokens += info.tokens;
            st.* = if (info.truncated) .truncated else .done;
        }
        try w.e.store.commit(rows, w.slab[0 .. rows.len * w.e.options.dim], w.statuses[0..rows.len]);
        w.e.lock();
        defer w.e.unlock();
        w.e.report.tokens += tokens;
    }

    fn writeBody(w: *Worker, rows: []const u32) !void {
        const o = w.e.options;
        w.body.clearRetainingCapacity();
        const out = &w.body.writer;
        try out.writeAll("{\"instances\":[");
        for (rows, 0..) |row, i| {
            try out.writeAll(if (i == 0) "{" else ",{");
            if (o.task_type) |t| {
                try out.writeAll("\"task_type\":");
                try std.json.Stringify.encodeJsonString(t, .{}, out);
                try out.writeByte(',');
            }
            try out.writeAll("\"content\":");
            try std.json.Stringify.encodeJsonString(w.e.corpus.doc(row), .{}, out);
            try out.writeByte('}');
        }
        try out.print("],\"parameters\":{{\"outputDimensionality\":{d},\"autoTruncate\":{}}}}}", .{ o.dim, o.auto_truncate });
    }

    fn request(w: *Worker, rows: []const u32) Outcome {
        w.detail = "";
        return w.send(rows) catch |err| switch (err) {
            error.OutOfMemory,
            error.CertificateBundleLoadFailure,
            error.TlsInitializationFailed,
            => .{ .fatal = err },
            else => .transient,
        };
    }

    fn send(w: *Worker, rows: []const u32) !Outcome {
        const e = w.e;
        try w.writeBody(rows);

        var token_buf: [max_token + 7]u8 = undefined;
        var generation: u32 = 0;
        var headers: std.http.Client.Request.Headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        };
        var key_header: [1]std.http.Header = undefined;
        var key_headers: []const std.http.Header = &.{};
        switch (e.options.credential) {
            .none => {},
            .api_key => |key| {
                key_header[0] = .{ .name = "x-goog-api-key", .value = key };
                key_headers = &key_header;
            },
            .token => {
                @memcpy(token_buf[0..7], "Bearer ");
                const token, generation = e.copyToken(token_buf[7..]);
                headers.authorization = .{ .override = token_buf[0 .. 7 + token.len] };
            },
        }

        var req = try e.client.request(.POST, e.uri, .{
            .redirect_behavior = .unhandled,
            .headers = headers,
            .privileged_headers = key_headers,
        });
        defer req.deinit();
        w.arm(req.connection.?.stream_reader.stream);
        defer w.disarm();

        try req.sendBodyComplete(w.body.written());
        var response = try req.receiveHead(&.{});
        const status = @backingInt(response.head.status);
        var retry_after_ms: i64 = 0;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            const s = std.fmt.parseInt(u16, h.value, 10) catch 0;
            retry_after_ms = @min(@as(i64, s) * 1000, e.options.backoff_cap_ms);
        };
        const reader = response.reader(w.transfer);

        if (status != 200) {
            const text = reader.peekGreedy(1) catch "";
            const n = @min(text.len, w.detail_buf.len);
            @memcpy(w.detail_buf[0..n], text[0..n]);
            w.detail = w.detail_buf[0..n];
            _ = reader.discardRemaining() catch {};
        }
        return switch (status) {
            200 => {
                w.decode(reader, rows.len) catch |err| {
                    // Before the first success this is a configuration mistake.
                    if (err == error.DimensionMismatch) {
                        e.lock();
                        defer e.unlock();
                        if (!e.proven) return .{ .fatal = err };
                    }
                    return .transient;
                };
                return .ok;
            },
            400, 413 => .refused,
            401 => if (e.options.credential == .token) .{ .unauthorized = generation } else .{ .fatal = error.Unauthorized },
            408, 500...599 => .transient,
            429 => .{ .throttled = retry_after_ms },
            else => .{ .fatal = error.UnexpectedStatus },
        };
    }

    fn decode(w: *Worker, reader: *Io.Reader, n: usize) !void {
        const dim = w.e.options.dim;
        const rows = w.slab[0 .. n * dim];
        const infos = w.infos[0..n];
        if (w.e.options.decoder == .stream) return stream_parser.decode(reader, rows, dim, infos);

        w.raw.clearRetainingCapacity();
        _ = try reader.streamRemaining(&w.raw.writer);
        _ = w.dom.reset(.retain_capacity);
        const parsed = try vertex.VertexPredictEmbeddingResponse.fromJson(w.dom.allocator(), w.raw.written());
        const predictions = parsed.value.predictions orelse return error.RowCountMismatch;
        if (predictions.len != n) return error.RowCountMismatch;
        for (predictions, infos, 0..) |p, *info, i| {
            const emb = p.embeddings orelse return error.MissingValues;
            const values = emb.values orelse return error.MissingValues;
            if (values.len != dim) return error.DimensionMismatch;
            @memcpy(rows[i * dim ..][0..dim], values);
            const stats = emb.statistics orelse continue;
            info.* = .{ .tokens = stats.token_count orelse 0, .truncated = stats.truncated orelse false };
        }
    }

    fn arm(w: *Worker, stream: Io.net.Stream) void {
        w.watch.lockUncancelable(w.e.io);
        defer w.watch.unlock(w.e.io);
        w.stream = stream;
        w.deadline_ms = w.e.nowMs() + w.e.options.request_timeout_ms;
    }

    fn disarm(w: *Worker) void {
        w.watch.lockUncancelable(w.e.io);
        defer w.watch.unlock(w.e.io);
        w.stream = null;
    }

    /// Breaks an overdue request so that its worker sees a failed read.
    fn checkDeadline(w: *Worker, now_ms: i64) bool {
        w.watch.lockUncancelable(w.e.io);
        defer w.watch.unlock(w.e.io);
        const s = w.stream orelse return false;
        if (now_ms < w.deadline_ms) return false;
        s.shutdown(w.e.io, .both) catch {};
        w.stream = null;
        return true;
    }
};

pub const Result = struct {
    report: Report,
    /// Set when the run stopped early. The store keeps what was committed.
    failure: ?anyerror,
    detail_buf: [512]u8,
    detail_len: usize,
};

/// Credentials may leave the machine only over TLS.
fn credentialMayTravel(uri: std.Uri) bool {
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    var buf: [Io.net.HostName.max_len]u8 = undefined;
    const host = Io.net.HostName.fromUri(uri, &buf) catch return false;
    return std.mem.eql(u8, host.bytes, "127.0.0.1") or std.mem.eql(u8, host.bytes, "localhost");
}

pub fn fingerprint(corpus: Corpus, o: Options) u64 {
    var h = std.hash.Wyhash.init(o.dim);
    h.update(o.model);
    h.update(&.{0});
    h.update(o.task_type orelse "");
    h.update(&.{ 0, @intFromBool(o.auto_truncate) });
    h.update(corpus.text);
    return h.final();
}

/// Embeds every pending row of `store`. `gpa` must be thread-safe.
pub fn run(io: Io, gpa: std.mem.Allocator, corpus: Corpus, store: *Store, options: Options) !Result {
    if (options.workers == 0 or options.max_instances == 0 or options.max_attempts == 0 or options.dim == 0) return error.InvalidOptions;
    if (options.dim != store.header.dim or corpus.len() != store.header.rows) return error.InvalidOptions;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = try std.fmt.allocPrint(arena, "{s}/models/{s}:predict", .{ options.base_url, options.model });
    const uri = try std.Uri.parse(url);
    if (options.credential != .none and !credentialMayTravel(uri)) return error.CredentialNeedsHttps;

    const e = try arena.create(Engine);
    e.* = .{
        .io = io,
        .gpa = gpa,
        .corpus = corpus,
        .store = store,
        .options = options,
        .uri = uri,
        .client = .{ .allocator = gpa, .io = io, .read_buffer_size = 64 * 1024, .write_buffer_size = 16 * 1024 },
        .limit = @floatFromInt(options.workers),
        .last_progress_ms = undefined,
        .proven = std.mem.findAny(Status, store.status, &.{ .done, .truncated }) != null,
    };
    defer e.client.deinit();
    e.client.connection_pool.free_size = options.workers;
    e.last_progress_ms = e.nowMs();
    if (options.credential == .token) try e.refreshToken(0);

    const workers = try arena.alloc(Worker, options.workers);
    var made: usize = 0;
    defer for (workers[0..made]) |*w| w.deinit();
    var seed: u64 = undefined;
    io.random(std.mem.asBytes(&seed));
    for (workers, 0..) |*w, i| {
        w.* = try .init(e, arena, seed +% i);
        made += 1;
    }

    try supervise(e, workers, arena, Worker.run);

    // Refusals near the end have no later success to confirm them. Embed one
    // document again that is known to be good.
    if (e.failure == null and e.held_len > 0) {
        if (std.mem.findAny(Status, store.status, &.{ .done, .truncated })) |row| {
            workers[0].rows[0] = @intCast(row);
            try supervise(e, workers[0..1], arena, Worker.runCanary);
        } else e.fail(error.EveryRequestRefused, workers[0].detail);
    }

    var report = e.report;
    report.rows = store.status.len;
    for (store.status) |st| switch (st) {
        .done => report.done += 1,
        .truncated => report.truncated += 1,
        .rejected => report.rejected += 1,
        else => report.pending += 1,
    };
    return .{ .report = report, .failure = e.failure, .detail_buf = e.detail_buf, .detail_len = e.detail.len };
}

/// Runs `body` on one thread per worker, and enforces the time limits.
fn supervise(e: *Engine, workers: []Worker, arena: std.mem.Allocator, comptime body: fn (*Worker) void) !void {
    const Thread = struct {
        fn main(w: *Worker, live: *std.atomic.Value(usize)) void {
            defer _ = live.fetchSub(1, .acq_rel);
            body(w);
        }
    };
    const threads = try arena.alloc(std.Thread, workers.len);
    var live: std.atomic.Value(usize) = .init(0);
    var spawned: usize = 0;
    for (threads, workers) |*t, *w| {
        _ = live.fetchAdd(1, .acq_rel);
        t.* = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Thread.main, .{ w, &live }) catch |err| {
            _ = live.fetchSub(1, .acq_rel);
            // Fewer workers than asked for still finish the job.
            if (spawned == 0) return err;
            break;
        };
        spawned += 1;
    }
    while (live.load(.acquire) > 0) {
        e.io.sleep(.fromMilliseconds(20), .awake) catch {};
        const now = e.nowMs();
        var overdue: u64 = 0;
        for (workers) |*w| overdue += @intFromBool(w.checkDeadline(now));
        e.lock();
        e.report.timeouts += overdue;
        const idle = now - e.last_progress_ms;
        e.unlock();
        if (!e.stopping.load(.acquire) and idle > e.options.no_progress_ms) e.fail(error.NoProgress, "");
    }
    for (threads[0..spawned]) |t| t.join();
}

test "corpus lines" {
    const gpa = std.testing.allocator;
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "", &.{} },
        .{ "a", &.{"a"} },
        .{ "a\n", &.{"a"} },
        .{ "a\r\n\nb", &.{ "a", "", "b" } },
    }) |case| {
        const c = try Corpus.init(gpa, case[0]);
        defer c.deinit(gpa);
        try std.testing.expectEqual(case[1].len, c.len());
        for (case[1], 0..) |want, i| try std.testing.expectEqualStrings(want, c.doc(i));
    }
}

test "credentials stay off plain http, except on loopback" {
    try std.testing.expect(credentialMayTravel(try .parse("https://aiplatform.googleapis.com/v1")));
    try std.testing.expect(credentialMayTravel(try .parse("http://127.0.0.1:80/v1")));
    try std.testing.expect(!credentialMayTravel(try .parse("http://example.com/v1")));
    try std.testing.expect(!credentialMayTravel(try .parse("http://127.0.0.1.example.com/v1")));
}
