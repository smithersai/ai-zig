//! Durable batch client for fal's queue protocol.
//!
//! A few workers multiplex many remote jobs. Each job is a small state machine
//! whose paid-for transitions are journaled before they are relied upon, so a
//! crash, a dropped connection or a deadline costs a re-download at worst and
//! never a silent second generation.

const std = @import("std");
const Io = std.Io;
const journal = @import("journal.zig");
const Journal = journal.Journal;
const Allocator = std.mem.Allocator;

pub const Job = struct {
    /// Output file stem, unique within a run: [A-Za-z0-9_-][A-Za-z0-9._-]*
    name: []const u8,
    /// Endpoint path such as "fal-ai/flux/dev".
    model: []const u8,
    /// Request body, already serialized JSON.
    input: []const u8,
};

pub const Config = struct {
    base_url: []const u8 = "https://queue.fal.run",
    api_key: []const u8,
    workers: u16 = 8,
    /// Upper bound on jobs submitted and not yet collected.
    max_in_flight: u32 = 256,
    poll_min_ms: u64 = 100,
    poll_max_ms: u64 = 2_000,
    api_timeout_ms: u64 = 30_000,
    /// Limit for one connection's worth of an asset download.
    download_timeout_ms: u64 = 600_000,
    /// Consecutive transient errors tolerated by one job.
    max_attempts: u32 = 8,
    /// Stop after this long; unfinished jobs stay collectable by a later run.
    deadline_ms: ?u64 = null,
    /// Send again when it is unknown whether an earlier submit was accepted.
    /// Off by default: it can buy the same generation twice.
    resubmit_ambiguous: bool = false,
    /// Buy a new generation for jobs that terminally failed in an earlier run.
    retry_failed: bool = false,
    max_asset_bytes: u64 = 8 << 30,
};

pub const State = enum { pending, running, done, failed, ambiguous };

pub const Outcome = struct {
    state: State,
    why: []const u8 = "",
    files: []const journal.FileRecord = &.{},
    reused: bool = false,
};

pub const Stats = struct {
    submits: u64 = 0,
    polls: u64 = 0,
    downloaded_bytes: u64 = 0,
    resumed_downloads: u64 = 0,
    transient_errors: u64 = 0,
    reused: u64 = 0,
};

const max_api_body = 32 << 20;

const Slot = struct {
    job: Job,
    key: [64]u8,
    state: State = .pending,
    status_url: []const u8 = "",
    response_url: []const u8 = "",
    why: []const u8 = "",
    files: []const journal.FileRecord = &.{},
    attempts: u32 = 0,
    next_at: i64 = 0,
    since: i64 = 0,
    busy: bool = false,
    reused: bool = false,
    /// Out of attempts for this run. Read only while the slot is not busy.
    parked: bool = false,

    fn live(s: *const Slot) bool {
        return s.busy or (!s.parked and (s.state == .pending or s.state == .running));
    }
};

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    cfg: Config,
    dir: Io.Dir,
    auth: []const u8,
    http: std.http.Client,
    /// Never pools. A paid POST must not race a server closing an idle connection.
    http_once: std.http.Client,
    log: Journal,
    /// Strings that live as long as the engine. Guarded by `mutex`.
    arena: std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    slots: []Slot = &.{},
    stop_at: ?i64 = null,
    fatal: ?anyerror = null,
    stats: Stats = .{},

    /// `dir` receives outputs and the journal and must outlive the engine.
    pub fn init(gpa: Allocator, io: Io, dir: Io.Dir, cfg: Config) !Engine {
        for (cfg.api_key) |c| if (!std.ascii.isPrint(c)) return error.InvalidApiKey;
        const auth = try std.fmt.allocPrint(gpa, "Key {s}", .{cfg.api_key});
        errdefer gpa.free(auth);
        return .{
            .gpa = gpa,
            .io = io,
            .cfg = cfg,
            .dir = dir,
            .auth = auth,
            .http = .{ .allocator = gpa, .io = io },
            .http_once = .{ .allocator = gpa, .io = io },
            .log = try Journal.open(gpa, io, dir, "falq.journal"),
            .arena = .init(gpa),
        };
    }

    pub fn deinit(e: *Engine) void {
        e.http.deinit();
        e.http_once.deinit();
        e.log.deinit();
        e.arena.deinit();
        e.gpa.free(e.auth);
    }

    /// Runs `jobs` to completion, failure or the deadline. The returned slice
    /// and its strings are owned by the engine.
    pub fn run(e: *Engine, jobs: []const Job) ![]const Outcome {
        const a = e.arena.allocator();
        e.slots = try a.alloc(Slot, jobs.len);
        e.fatal = null;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (jobs, e.slots) |job, *s| {
            if (!validName(job.name)) return error.InvalidJobName;
            if (!validModel(job.model)) return error.InvalidModel;
            if ((try names.getOrPut(a, job.name)).found_existing) return error.DuplicateJobName;
            s.* = .{ .job = job, .key = keyOf(job) };
            try e.restore(s);
        }

        const start = e.nowMs();
        e.stop_at = if (e.cfg.deadline_ms) |d| start + @as(i64, @intCast(d)) else null;
        for (e.slots) |*s| s.since = start;

        var group: Io.Group = .init;
        defer group.cancel(e.io);
        for (0..@max(1, @min(e.cfg.workers, jobs.len))) |_| try group.concurrent(e.io, worker, .{e});
        try group.await(e.io);
        if (e.fatal) |err| return err;

        const out = try a.alloc(Outcome, jobs.len);
        for (e.slots, out) |s, *o| o.* = .{ .state = s.state, .why = s.why, .files = s.files, .reused = s.reused };
        return out;
    }

    fn restore(e: *Engine, s: *Slot) !void {
        const entry = e.log.entries.get(&s.key) orelse return;
        switch (entry.last) {
            .rejected => {},
            .intent => if (!e.cfg.resubmit_ambiguous) {
                s.state = .ambiguous;
                s.why = "an earlier submit has no recorded answer";
            },
            .failed => if (!e.cfg.retry_failed) {
                s.state = .failed;
                s.why = entry.why orelse "";
            },
            .submitted, .done => {
                s.status_url = entry.status_url orelse return error.JournalCorrupt;
                s.response_url = entry.response_url orelse return error.JournalCorrupt;
                s.reused = true;
                e.stats.reused += 1;
                s.state = .running;
                if (entry.last == .done and try e.filesIntact(entry.files)) {
                    s.state = .done;
                    s.files = entry.files;
                }
            },
        }
    }

    fn filesIntact(e: *Engine, files: []const journal.FileRecord) !bool {
        for (files) |f| {
            const file = e.dir.openFile(e.io, f.path, .{}) catch return false;
            defer file.close(e.io);
            if (try file.length(e.io) != f.bytes) return false;
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            var buf: [64 << 10]u8 = undefined;
            var off: u64 = 0;
            while (true) {
                const n = try file.readPositionalAll(e.io, &buf, off);
                h.update(buf[0..n]);
                off += n;
                if (n < buf.len) break;
            }
            const hex = std.fmt.bytesToHex(h.finalResult(), .lower);
            if (!std.mem.eql(u8, &hex, f.sha256)) return false;
        }
        return true;
    }

    // --- scheduling -------------------------------------------------------

    fn worker(e: *Engine) Io.Cancelable!void {
        while (true) {
            const s = (try e.take()) orelse return;
            const next = e.step(s) catch |err| switch (err) {
                error.Canceled => |c| return c,
                else => {
                    try e.mutex.lock(e.io);
                    defer e.mutex.unlock(e.io);
                    if (e.fatal == null) e.fatal = err;
                    s.busy = false;
                    e.wake.broadcast(e.io);
                    return;
                },
            };
            try e.mutex.lock(e.io);
            defer e.mutex.unlock(e.io);
            s.state = next;
            s.busy = false;
            e.wake.broadcast(e.io);
        }
    }

    /// Blocks until a job is due. Null means there is nothing left to do.
    fn take(e: *Engine) Io.Cancelable!?*Slot {
        try e.mutex.lock(e.io);
        defer e.mutex.unlock(e.io);
        while (true) {
            if (e.fatal != null) return null;
            const now = e.nowMs();
            if (e.stop_at) |t| if (now >= t) return null;

            var best: ?*Slot = null;
            var live = false;
            var in_flight: u32 = 0;
            for (e.slots) |*s| {
                if (s.busy or (s.state == .running and !s.parked)) in_flight += 1;
            }
            for (e.slots) |*s| {
                if (!s.live()) continue;
                live = true;
                if (s.busy) continue;
                if (s.state == .pending and in_flight >= e.cfg.max_in_flight) continue;
                if (best == null or s.next_at < best.?.next_at) best = s;
            }
            if (!live) return null;

            var wait_ms: ?i64 = if (e.stop_at) |t| t - now else null;
            if (best) |s| {
                if (s.next_at <= now) {
                    s.busy = true;
                    return s;
                }
                wait_ms = @min(wait_ms orelse std.math.maxInt(i64), s.next_at - now);
            }
            if (wait_ms) |ms| {
                e.wake.waitTimeout(e.io, &e.mutex, timeoutMs(@intCast(ms))) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => |c| return c,
                };
            } else try e.wake.wait(e.io, &e.mutex);
        }
    }

    /// Advances one job. Only the worker that marked it busy may touch it.
    fn step(e: *Engine, s: *Slot) !State {
        return switch (s.state) {
            .pending => e.submit(s),
            .running => e.poll(s),
            else => unreachable,
        };
    }

    // --- transitions ------------------------------------------------------

    fn submit(e: *Engine, s: *Slot) !State {
        const url = try std.fmt.allocPrint(e.gpa, "{s}/{s}", .{ e.cfg.base_url, s.job.model });
        defer e.gpa.free(url);

        try e.log.append(.{ .e = .intent, .k = &s.key, .name = s.job.name }, true);
        e.count("submits", 1);
        var call: Call = .{ .e = e, .method = .POST, .url = url, .body = s.job.input };
        defer call.deinit();
        try call.perform();

        const code = call.status orelse {
            if (!call.sent) return e.notAccepted(s, &call, "cannot connect");
            return e.unknownSubmit(s, "connection lost after sending the request");
        };
        if (code == 429 or code == 503) return e.notAccepted(s, &call, "queue refused the job");
        if (code == 401 or code == 403) {
            try e.log.append(.{ .e = .rejected, .k = &s.key }, true);
            return error.Unauthorized;
        }
        if (code >= 400 and code < 500 and code != 408) return e.fail(s, code, call.text());
        if (code < 200 or code >= 300) return e.unknownSubmit(s, "server error while submitting");

        const Ack = struct { request_id: []const u8, status_url: []const u8, response_url: []const u8 };
        const ack = std.json.parseFromSlice(Ack, e.gpa, call.text(), .{ .ignore_unknown_fields = true }) catch
            return e.unknownSubmit(s, "unreadable submit answer");
        defer ack.deinit();
        const v = ack.value;
        try e.log.append(.{
            .e = .submitted,
            .k = &s.key,
            .id = v.request_id,
            .status_url = v.status_url,
            .response_url = v.response_url,
        }, true);
        s.status_url = try e.keep(v.status_url);
        s.response_url = try e.keep(v.response_url);
        s.attempts = 0;
        s.since = e.nowMs();
        s.next_at = s.since + @as(i64, @intCast(e.cfg.poll_min_ms));
        return .running;
    }

    fn poll(e: *Engine, s: *Slot) !State {
        // These come from the server and carry our key; never follow them elsewhere.
        if (!sameOrigin(e.cfg.base_url, s.status_url) or !sameOrigin(e.cfg.base_url, s.response_url))
            return error.UntrustedQueueUrl;

        e.count("polls", 1);
        var call: Call = .{ .e = e, .method = .GET, .url = s.status_url };
        defer call.deinit();
        try call.perform();
        const code = call.status orelse return e.again(s, &call, "status request failed");
        if (code == 401 or code == 403) return error.Unauthorized;
        if (code == 404) return e.fail(s, code, "the queue no longer knows this request");
        if (code < 200 or code >= 300) return e.again(s, &call, "status request refused");

        const Status = struct { status: []const u8, @"error": ?std.json.Value = null };
        const st = std.json.parseFromSlice(Status, e.gpa, call.text(), .{ .ignore_unknown_fields = true }) catch
            return e.again(s, &call, "unreadable status");
        defer st.deinit();
        if (!std.mem.eql(u8, st.value.status, "COMPLETED")) {
            const now = e.nowMs();
            s.attempts = 0;
            // Waiting an eighth of the elapsed time bounds the added latency.
            const gap = std.math.clamp(@divTrunc(now - s.since, 8), @as(i64, @intCast(e.cfg.poll_min_ms)), @as(i64, @intCast(e.cfg.poll_max_ms)));
            s.next_at = now + gap;
            return .running;
        }
        if (st.value.@"error") |err| if (err != .null) return e.fail(s, code, call.text());
        return e.collect(s);
    }

    fn collect(e: *Engine, s: *Slot) !State {
        var call: Call = .{ .e = e, .method = .GET, .url = s.response_url };
        defer call.deinit();
        try call.perform();
        const code = call.status orelse return e.again(s, &call, "result request failed");
        if (code == 401 or code == 403) return error.Unauthorized;
        if (code == 408 or code == 429 or code >= 500) return e.again(s, &call, "result not available yet");
        if (code < 200 or code >= 300) return e.fail(s, code, call.text());

        var scratch: std.heap.ArenaAllocator = .init(e.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const doc = std.json.parseFromSliceLeaky(std.json.Value, a, call.text(), .{}) catch
            return e.again(s, &call, "unreadable result");
        var assets: std.ArrayList(Asset) = .empty;
        try findAssets(a, doc, &assets);

        const files = try a.alloc(journal.FileRecord, assets.items.len + 1);
        for (assets.items, files[1..], 0..) |asset, *rec, i| {
            const path = try std.fmt.allocPrint(a, "{s}-{d}.{s}", .{ s.job.name, i, extension(asset) });
            rec.* = e.saveAsset(a, asset.url, path) catch |err| switch (err) {
                error.Transient => return e.again(s, &call, "asset download failed"),
                error.Gone => return e.fail(s, 0, "an asset is no longer available"),
                else => return err,
            };
        }
        const json_path = try std.fmt.allocPrint(a, "{s}.json", .{s.job.name});
        files[0] = try e.saveBytes(a, json_path, call.text());

        try e.log.append(.{ .e = .done, .k = &s.key, .files = files }, true);
        const kept = try e.keepFiles(files);
        s.files = kept;
        return .done;
    }

    fn notAccepted(e: *Engine, s: *Slot, call: *const Call, why: []const u8) !State {
        // Losing this record is safe: the bare intent reads as ambiguous.
        try e.log.append(.{ .e = .rejected, .k = &s.key }, false);
        return e.again(s, call, why);
    }

    fn unknownSubmit(e: *Engine, s: *Slot, why: []const u8) !State {
        if (e.cfg.resubmit_ambiguous and s.attempts < e.cfg.max_attempts) {
            s.attempts += 1;
            s.next_at = e.nowMs() + backoffMs(s.attempts);
            return .pending;
        }
        s.why = why;
        return .ambiguous;
    }

    /// Retries the same state later. Out of attempts, the job is set aside for
    /// this run only; its journal state is untouched, so a later run resumes it.
    fn again(e: *Engine, s: *Slot, call: *const Call, why: []const u8) !State {
        e.count("transient_errors", 1);
        s.attempts += 1;
        s.why = why;
        if (s.attempts >= e.cfg.max_attempts) {
            s.parked = true;
            return s.state;
        }
        const server_ms: i64 = @intCast(@min(call.retry_after_s, 3600) * 1000);
        s.next_at = e.nowMs() + @max(server_ms, backoffMs(s.attempts));
        return s.state;
    }

    fn fail(e: *Engine, s: *Slot, code: u16, detail: []const u8) !State {
        var buf: [512]u8 = undefined;
        const short = detail[0..@min(detail.len, 400)];
        const text = if (std.unicode.utf8ValidateSlice(short)) short else "(non-text error body)";
        const why = std.fmt.bufPrint(&buf, "{d}: {s}", .{ code, text }) catch unreachable;
        try e.log.append(.{ .e = .failed, .k = &s.key, .why = why }, true);
        s.why = try e.keep(why);
        return .failed;
    }

    // --- files ------------------------------------------------------------

    fn saveBytes(e: *Engine, a: Allocator, path: []const u8, bytes: []const u8) !journal.FileRecord {
        const part = try std.fmt.allocPrint(a, "{s}.part", .{path});
        {
            const f = try e.dir.createFile(e.io, part, .{});
            defer f.close(e.io);
            try f.writePositionalAll(e.io, bytes, 0);
            try f.sync(e.io);
        }
        try e.dir.rename(part, e.dir, path, e.io);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return .{ .path = path, .bytes = bytes.len, .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) };
    }

    fn saveAsset(e: *Engine, a: Allocator, url: []const u8, path: []const u8) !journal.FileRecord {
        if (std.mem.startsWith(u8, url, "data:")) {
            const comma = std.mem.findScalar(u8, url, ',') orelse return error.Gone;
            if (!std.mem.endsWith(u8, url[0..comma], ";base64")) return error.Gone;
            const dec = std.base64.standard.Decoder;
            const buf = try a.alloc(u8, dec.calcSizeForSlice(url[comma + 1 ..]) catch return error.Gone);
            dec.decode(buf, url[comma + 1 ..]) catch return error.Gone;
            return e.saveBytes(a, path, buf);
        }

        const part = try std.fmt.allocPrint(a, "{s}.part", .{path});
        const f = try e.dir.createFile(e.io, part, .{});
        defer f.close(e.io);
        var d: Download = .{ .e = e, .url = url, .file = f };
        var stalls: u32 = 0;
        while (true) {
            const before = d.offset;
            d.result = error.Transient;
            try timed(e.io, e.cfg.download_timeout_ms, Download.attempt, .{&d});
            e.count("downloaded_bytes", d.received);
            if (d.result) |_| break else |err| switch (err) {
                error.Transient => {
                    // Keep going for as long as each connection makes progress.
                    if (d.offset > before) stalls = 0 else stalls += 1;
                    if (stalls >= 3) return error.Transient;
                    try e.io.sleep(.fromMilliseconds(backoffMs(stalls)), .awake);
                    if (d.offset > 0) e.count("resumed_downloads", 1);
                },
                else => |x| return x,
            }
        }
        try f.sync(e.io);
        try e.dir.rename(part, e.dir, path, e.io);
        const hex = std.fmt.bytesToHex(d.hash.finalResult(), .lower);
        return .{ .path = path, .bytes = d.offset, .sha256 = try a.dupe(u8, &hex) };
    }

    // --- small helpers ----------------------------------------------------

    fn nowMs(e: *Engine) i64 {
        return Io.Clock.awake.now(e.io).toMilliseconds();
    }

    fn count(e: *Engine, comptime field: []const u8, n: u64) void {
        _ = @atomicRmw(u64, &@field(e.stats, field), .Add, n, .monotonic);
    }

    fn keep(e: *Engine, bytes: []const u8) ![]const u8 {
        try e.mutex.lock(e.io);
        defer e.mutex.unlock(e.io);
        return e.arena.allocator().dupe(u8, bytes);
    }

    fn keepFiles(e: *Engine, files: []const journal.FileRecord) ![]const journal.FileRecord {
        const out = blk: {
            try e.mutex.lock(e.io);
            defer e.mutex.unlock(e.io);
            break :blk try e.arena.allocator().alloc(journal.FileRecord, files.len);
        };
        for (files, out) |f, *o| o.* = .{ .path = try e.keep(f.path), .bytes = f.bytes, .sha256 = try e.keep(f.sha256) };
        return out;
    }
};

/// One authenticated queue API exchange.
const Call = struct {
    e: *Engine,
    method: std.http.Method,
    url: []const u8,
    body: ?[]const u8 = null,
    /// True once any request byte may have left this machine.
    sent: bool = false,
    status: ?u16 = null,
    retry_after_s: u64 = 0,
    out: ?[]u8 = null,

    fn deinit(c: *Call) void {
        if (c.out) |o| c.e.gpa.free(o);
    }

    fn text(c: *const Call) []const u8 {
        return c.out orelse "";
    }

    fn perform(c: *Call) !void {
        try timed(c.e.io, c.e.cfg.api_timeout_ms, attempt, .{c});
    }

    /// Any failure leaves `status` null; `sent` tells whether it may have landed.
    fn attempt(c: *Call) void {
        c.exchange() catch {
            c.status = null;
        };
    }

    fn exchange(c: *Call) !void {
        const e = c.e;
        const uri = try std.Uri.parse(c.url);
        const client = if (c.body == null) &e.http else &e.http_once;
        var req = try client.request(c.method, uri, .{
            .keep_alive = c.body == null,
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = .{ .override = e.auth },
                .content_type = if (c.body != null) .{ .override = "application/json" } else .default,
                .accept_encoding = .{ .override = "identity" },
            },
        });
        defer req.deinit();
        c.sent = true;
        if (c.body) |b| {
            req.transfer_encoding = .{ .content_length = b.len };
            var bw = try req.sendBodyUnflushed(&.{});
            try bw.writer.writeAll(b);
            try bw.end();
            try req.connection.?.flush();
        } else try req.sendBodiless();

        var res = try req.receiveHead(&.{});
        var it = res.head.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            c.retry_after_s = std.fmt.parseInt(u64, h.value, 10) catch 0;
        };
        const code = @backingInt(res.head.status);
        var buf: [4096]u8 = undefined;
        c.out = try res.reader(&buf).allocRemaining(e.gpa, .limited(max_api_body));
        c.status = code;
    }
};

/// Streams one asset to disk. Interrupted transfers continue from the last byte
/// written when the origin proves with an ETag that the content is unchanged.
const Download = struct {
    e: *Engine,
    url: []const u8,
    file: Io.File,
    offset: u64 = 0,
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    etag_buf: [256]u8 = undefined,
    etag_len: usize = 0,
    received: u64 = 0,
    result: anyerror!void = {},

    fn attempt(d: *Download) void {
        d.received = 0;
        d.result = d.exchange() catch |err| switch (err) {
            error.Gone, error.AssetTooLarge, error.UntrustedAssetUrl => |x| x,
            error.NoSpaceLeft, error.InputOutput, error.DiskQuota => |x| x,
            else => error.Transient,
        };
    }

    fn restart(d: *Download) !void {
        try d.file.setLength(d.e.io, 0);
        d.offset = 0;
        d.hash = .init(.{});
    }

    fn exchange(d: *Download) !void {
        const e = d.e;
        const uri = std.Uri.parse(d.url) catch return error.UntrustedAssetUrl;
        const https_only = std.ascii.startsWithIgnoreCase(e.cfg.base_url, "https:");
        if (https_only and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.UntrustedAssetUrl;

        if (d.offset > 0 and d.etag_len == 0) try d.restart();
        var range_buf: [48]u8 = undefined;
        const ranged = [_]std.http.Header{
            .{ .name = "range", .value = try std.fmt.bufPrint(&range_buf, "bytes={d}-", .{d.offset}) },
            .{ .name = "if-range", .value = d.etag_buf[0..d.etag_len] },
        };
        // No authorization here: assets live on another host.
        var req = try e.http.request(.GET, uri, .{
            .extra_headers = if (d.offset > 0) &ranged else &.{},
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        defer req.deinit();
        try req.sendBodiless();
        var redirect: [8 << 10]u8 = undefined;
        var res = try req.receiveHead(&redirect);

        const code = @backingInt(res.head.status);
        if (code == 403 or code == 404 or code == 410) return error.Gone;
        if (code != 200 and code != 206) return error.Transient;

        var etag: []const u8 = "";
        var range: []const u8 = "";
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "etag")) etag = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "content-range")) range = h.value;
        }
        if (code == 206) {
            var want: [48]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&want, "bytes {d}-", .{d.offset});
            if (!std.mem.startsWith(u8, range, prefix)) {
                d.etag_len = 0;
                return error.Transient;
            }
        } else if (d.offset > 0) try d.restart();
        // Weak validators do not promise identical bytes.
        d.etag_len = 0;
        if (etag.len > 0 and etag.len <= d.etag_buf.len and etag[0] == '"') {
            @memcpy(d.etag_buf[0..etag.len], etag);
            d.etag_len = etag.len;
        }

        const length = res.head.content_length;
        if (length) |n| if (n > e.cfg.max_asset_bytes -| d.offset) return error.AssetTooLarge;
        var transfer: [64 << 10]u8 = undefined;
        const body = res.reader(&transfer);
        while (true) {
            const chunk = body.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.Transient,
            };
            if (d.offset + chunk.len > e.cfg.max_asset_bytes) return error.AssetTooLarge;
            try d.file.writePositionalAll(e.io, chunk, d.offset);
            d.hash.update(chunk);
            d.offset += chunk.len;
            d.received += chunk.len;
            body.toss(chunk.len);
        }
        if (length) |n| if (d.received != n) return error.Transient;
    }
};

/// Runs a blocking call that reports through its own context, cancelling it
/// once `ms` elapse.
fn timed(io: Io, ms: u64, comptime func: anytype, args: anytype) !void {
    const Race = union(enum) { call: void, timer: Io.Cancelable!void };
    var buf: [2]Race = undefined;
    var sel: Io.Select(Race) = .init(io, &buf);
    defer sel.cancelDiscard();
    try sel.concurrent(.call, func, args);
    try sel.concurrent(.timer, Io.sleep, .{ io, .fromMilliseconds(@intCast(ms)), .awake });
    _ = try sel.await();
}

fn timeoutMs(ms: u64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake } };
}

fn backoffMs(attempt: u32) i64 {
    return @min(@as(i64, 100) << @intCast(@min(attempt, 7)), 10_000);
}

/// Binds paid work to exactly what was asked for: a changed prompt is a new job.
pub fn keyOf(job: Job) [64]u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for ([_][]const u8{ job.name, job.model, job.input }) |part| {
        h.update(part);
        h.update(&.{0});
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 100 or s[0] == '.') return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-", c) == null) return false;
    return true;
}

fn validModel(s: []const u8) bool {
    if (s.len == 0) return false;
    var parts = std.mem.splitScalar(u8, s, '/');
    while (parts.next()) |p| if (!validName(p)) return false;
    return true;
}

fn sameOrigin(base: []const u8, url: []const u8) bool {
    const a = std.Uri.parse(base) catch return false;
    const b = std.Uri.parse(url) catch return false;
    if (b.user != null or b.password != null) return false;
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme) or a.port != b.port) return false;
    const ah = (a.host orelse return false).percent_encoded;
    const bh = (b.host orelse return false).percent_encoded;
    return std.ascii.eqlIgnoreCase(ah, bh);
}

const Asset = struct { url: []const u8, content_type: ?[]const u8 };

/// fal describes every produced file, whatever the model, as an object with a
/// `url`. Walking the document therefore covers images, video, audio and masks.
fn findAssets(a: Allocator, v: std.json.Value, out: *std.ArrayList(Asset)) !void {
    switch (v) {
        .array => |items| for (items.items) |item| try findAssets(a, item, out),
        .object => |map| {
            if (map.get("url")) |u| if (u == .string and isAssetUrl(u.string)) {
                const ct = map.get("content_type");
                try out.append(a, .{
                    .url = u.string,
                    .content_type = if (ct != null and ct.? == .string) ct.?.string else null,
                });
            };
            for (map.values()) |item| try findAssets(a, item, out);
        },
        else => {},
    }
}

fn isAssetUrl(s: []const u8) bool {
    for ([_][]const u8{ "https://", "http://", "data:" }) |p| if (std.mem.startsWith(u8, s, p)) return true;
    return false;
}

fn extension(asset: Asset) []const u8 {
    if (asset.content_type) |ct| {
        const known = [_][2][]const u8{
            .{ "image/png", "png" },   .{ "image/jpeg", "jpg" }, .{ "image/webp", "webp" },
            .{ "video/mp4", "mp4" },   .{ "audio/mpeg", "mp3" }, .{ "audio/wav", "wav" },
            .{ "audio/x-wav", "wav" },
        };
        for (known) |k| if (std.ascii.startsWithIgnoreCase(ct, k[0])) return k[1];
    }
    if (std.mem.startsWith(u8, asset.url, "data:")) return "bin";
    const uri = std.Uri.parse(asset.url) catch return "bin";
    const path = uri.path.percent_encoded;
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return "bin";
    const ext = path[dot + 1 ..];
    if (ext.len == 0 or ext.len > 5) return "bin";
    for (ext) |c| if (!std.ascii.isAlphanumeric(c)) return "bin";
    return ext;
}

const testing = std.testing;

test "origin check keeps the key at home" {
    const base = "https://queue.fal.run";
    try testing.expect(sameOrigin(base, "https://queue.fal.run/fal-ai/flux/requests/1/status"));
    try testing.expect(!sameOrigin(base, "http://queue.fal.run/x"));
    try testing.expect(!sameOrigin(base, "https://queue.fal.run.example.com/x"));
    try testing.expect(!sameOrigin(base, "https://queue.fal.run@example.com/x"));
    try testing.expect(!sameOrigin(base, "https://queue.fal.run:444/x"));
}

test "job names and models cannot leave their directory" {
    try testing.expect(validName("shot-01.v2"));
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "a b", "\x00" }) |bad| try testing.expect(!validName(bad));
    try testing.expect(validModel("fal-ai/flux/dev"));
    for ([_][]const u8{ "", "/x", "a//b", "a/../b", "a?b", "a#b" }) |bad| try testing.expect(!validModel(bad));
}

test "key separates fields" {
    const a = keyOf(.{ .name = "ab", .model = "c", .input = "{}" });
    const b = keyOf(.{ .name = "a", .model = "bc", .input = "{}" });
    try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "assets are found for any media shape" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"video":{"url":"https://c/x.mp4","content_type":"video/mp4"},
        \\ "images":[{"url":"https://c/a.png?sig=1"},{"url":"data:image/jpeg;base64,AA==","content_type":"image/jpeg"}],
        \\ "note":{"url":"not a link"},"seed":1}
    , .{});
    var out: std.ArrayList(Asset) = .empty;
    try findAssets(a, doc, &out);
    try testing.expectEqual(3, out.items.len);
    try testing.expectEqualStrings("mp4", extension(out.items[0]));
    try testing.expectEqualStrings("png", extension(out.items[1]));
    try testing.expectEqualStrings("jpg", extension(out.items[2]));
}
