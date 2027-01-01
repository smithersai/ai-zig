//! Candidate C, a crash-safe purchase ledger instead of a request wrapper.
//!
//! A job is a purchase with a name. Its intent reaches disk before any money
//! can be spent, and the account's own prediction feed (`GET /predictions`)
//! settles what a lost response or a killed process left unknown. The same feed
//! request reports progress for every running job, so status costs one request
//! per tick, not one per job.
//!
//!   fresh -> posting -> running -> ready -> done | failed
//!              |  ^
//!              v  | adopted from the feed, or proven absent and sent again
//!             doubt
const std = @import("std");
const api = @import("api.zig");
const exchange = @import("transport.zig").exchange;
const Allocator = std.mem.Allocator;

pub const Job = struct { key: []const u8, model: []const u8, input: std.json.Value };

pub const Options = struct {
    max_in_flight: u32 = 32,
    workers: u32 = 16,
    feed_interval_ms: u64 = 250,
    /// How long after a doubtful create the feed must still not show it before
    /// it counts as never bought. Must exceed the feed's real indexing lag.
    settle_ms: i64 = 1500,
    /// Allowance for clock error when dating feed entries against an intent.
    skew_ms: i64 = 2000,
};

const State = enum { fresh, posting, doubt, running, ready, saving, done, failed };

const Item = struct {
    job: Job,
    state: State = .fresh,
    id: []const u8 = "",
    urls: []const []const u8 = &.{},
    reason: []const u8 = "",
    intent_ms: i64 = 0,
    doubt_ms: i64 = 0,
    not_before: i64 = 0,
    tries: u6 = 0,
};

const Record = struct {
    t: enum { intent, void, id, done, fail },
    k: []const u8,
    ms: i64 = 0,
    /// Fingerprint of model and input (intent), or prediction ID (id).
    v: []const u8 = "",
};

pub const Summary = struct { done: usize = 0, failed: usize = 0, adopted: usize = 0, resumed: usize = 0 };

pub const Ledger = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    cfg: api.Config,
    opt: Options,
    dir: std.Io.Dir,
    journal: std.Io.File,
    offset: u64,
    lock: std.Io.Mutex = .init,
    items: []Item,
    by_id: std.StringHashMapUnmanaged(usize) = .empty,
    summary: Summary = .{},
    clock_offset_ms: i64 = 0,
    fatal: ?anyerror = null,

    /// Opens `dir`, takes an exclusive lock on its journal and replays it. Spends nothing.
    pub fn open(gpa: Allocator, cfg: api.Config, opt: Options, dir: std.Io.Dir, jobs: []const Job) !*Ledger {
        const io = cfg.io;
        const self = try gpa.create(Ledger);
        errdefer gpa.destroy(self);
        const journal = dir.createFile(io, "ledger.jsonl", .{ .read = true, .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err|
            return if (err == error.WouldBlock) error.LedgerInUse else err;
        errdefer journal.close(io);
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .cfg = cfg, .opt = opt, .dir = dir, .journal = journal, .offset = 0, .items = &.{} };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        self.items = try a.alloc(Item, jobs.len);
        var by_key: std.StringHashMapUnmanaged(usize) = .empty;
        for (jobs, self.items, 0..) |job, *item, i| {
            if (!validKey(job.key)) return error.InvalidJobKey;
            const slot = try by_key.getOrPut(a, job.key);
            if (slot.found_existing) return error.DuplicateJobKey;
            slot.value_ptr.* = i;
            item.* = .{ .job = job };
        }

        const log = try dir.readFileAlloc(io, "ledger.jsonl", a, .limited(1 << 30));
        while (std.mem.indexOfScalarPos(u8, log, self.offset, '\n')) |end| {
            const line = log[self.offset..end];
            const r = std.json.parseFromSliceLeaky(Record, a, line, .{}) catch return error.LedgerCorrupt;
            self.offset = end + 1;
            // Claims of jobs that are not in this run still block adoption.
            if (r.t == .id) try self.by_id.put(a, r.v, by_key.get(r.k) orelse std.math.maxInt(usize));
            const item = &self.items[by_key.get(r.k) orelse continue];
            switch (r.t) {
                .intent => {
                    if (!std.mem.eql(u8, r.v, &fingerprint(item.job))) return error.KeyReusedForDifferentInput;
                    item.state = .doubt;
                    item.intent_ms = r.ms;
                },
                .void => item.state = .fresh,
                .id => {
                    item.state = .running;
                    item.id = r.v;
                },
                .done => item.state = .done,
                .fail => {
                    item.state = .failed;
                    item.reason = r.v;
                },
            }
        }
        // A crash can tear only the last line, and nothing was sent on its strength.
        if (self.offset < log.len) try journal.setLength(io, self.offset);

        const now = api.nowMs(io);
        for (self.items) |*item| {
            if (item.state != .fresh) self.summary.resumed += 1;
            item.doubt_ms = now;
        }
        return self;
    }

    pub fn close(self: *Ledger) void {
        self.journal.close(self.cfg.io);
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    /// Runs until every job is done or failed, or the ledger cannot continue.
    pub fn run(self: *Ledger) !Summary {
        var spawned: usize = 0;
        const threads = try self.gpa.alloc(std.Thread, self.opt.workers);
        defer self.gpa.free(threads);
        // One read before any purchase checks the token and measures clock error.
        if (self.unfinished()) try self.preflight();
        for (threads) |*t| {
            t.* = std.Thread.spawn(.{}, worker, .{self}) catch |err| {
                self.stop(err);
                break;
            };
            spawned += 1;
        }
        while (self.unfinished()) {
            self.scanFeed() catch |err| self.stop(err);
            const next = api.nowMs(self.cfg.io) + @as(i64, @intCast(self.opt.feed_interval_ms));
            while (api.nowMs(self.cfg.io) < next and self.unfinished()) api.sleepMs(self.cfg.io, 5);
        }
        for (threads[0..spawned]) |t| t.join();
        if (self.fatal) |err| return err;
        for (self.items) |item| switch (item.state) {
            .done => self.summary.done += 1,
            else => self.summary.failed += 1,
        };
        return self.summary;
    }

    fn stop(self: *Ledger, err: anyerror) void {
        self.lock.lockUncancelable(self.cfg.io);
        defer self.lock.unlock(self.cfg.io);
        if (self.fatal == null) self.fatal = err;
    }

    fn unfinished(self: *Ledger) bool {
        self.lock.lockUncancelable(self.cfg.io);
        defer self.lock.unlock(self.cfg.io);
        if (self.fatal != null) return false;
        for (self.items) |item| if (item.state != .done and item.state != .failed) return true;
        return false;
    }

    fn preflight(self: *Ledger) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const url = try std.fmt.allocPrint(a, "{s}/predictions", .{self.cfg.base_url});
        for (0..7) |attempt| {
            switch (exchange(self.cfg.http, a, try api.getRequest(a, self.cfg, url))) {
                .http => |r| {
                    if (r.status == 401 or r.status == 403) return error.Unauthorized;
                    if (r.status == 200) {
                        if (r.date) |d| if (api.parseHttpDate(d)) |server| {
                            self.clock_offset_ms = server - api.nowMs(self.cfg.io);
                        };
                        return;
                    }
                },
                .lost => {},
            }
            api.sleepMs(self.cfg.io, @as(u64, 100) << @intCast(attempt));
        }
        return error.ProviderUnreachable;
    }

    // ---- journal; the caller holds the lock --------------------------------

    /// Returns only once the record is on stable storage.
    fn append(self: *Ledger, r: Record) !void {
        const line = try std.json.Stringify.valueAlloc(self.gpa, r, .{});
        defer self.gpa.free(line);
        const framed = try std.mem.concat(self.gpa, u8, &.{ line, "\n" });
        defer self.gpa.free(framed);
        try self.journal.writePositionalAll(self.cfg.io, framed, self.offset);
        self.offset += framed.len;
        try self.journal.sync(self.cfg.io);
    }

    fn claim(self: *Ledger, i: usize, id: []const u8) !void {
        const item = &self.items[i];
        const a = self.arena.allocator();
        const owned = try a.dupe(u8, id);
        try self.append(.{ .t = .id, .k = item.job.key, .v = owned });
        try self.by_id.put(a, owned, i);
        item.id = owned;
        item.state = .running;
        item.tries = 0;
    }

    fn fail(self: *Ledger, item: *Item, reason: []const u8) !void {
        item.reason = try self.arena.allocator().dupe(u8, reason);
        try self.append(.{ .t = .fail, .k = item.job.key, .v = item.reason });
        item.state = .failed;
    }

    // ---- workers: buy and download -----------------------------------------

    fn worker(self: *Ledger) void {
        while (self.unfinished()) {
            const did_work = self.step() catch |err| {
                self.stop(err);
                return;
            };
            if (!did_work) api.sleepMs(self.cfg.io, 5);
        }
    }

    fn step(self: *Ledger) !bool {
        const io = self.cfg.io;
        const i = blk: {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            if (self.fatal != null) return false;
            const now = api.nowMs(io);
            // Finished images first: they are paid for, and their URLs expire.
            for (self.items, 0..) |*item, i| if (item.state == .ready and item.not_before <= now) {
                item.state = .saving;
                break :blk i;
            };
            var in_flight: u32 = 0;
            for (self.items) |item| switch (item.state) {
                .posting, .doubt, .running => in_flight += 1,
                else => {},
            };
            if (in_flight >= self.opt.max_in_flight) return false;
            for (self.items, 0..) |*item, i| if (item.state == .fresh and item.not_before <= now) {
                try self.append(.{ .t = .intent, .k = item.job.key, .ms = now, .v = &fingerprint(item.job) });
                item.intent_ms = now;
                item.state = .posting;
                break :blk i;
            };
            return false;
        };
        if (self.items[i].state == .saving) try self.save(i) else try self.buy(i);
        return true;
    }

    fn buy(self: *Ledger, i: usize) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const item = &self.items[i];
        // No `Prefer: wait`: it would hide the paid ID until the image is ready.
        const reply = exchange(self.cfg.http, a, try api.createRequest(a, self.cfg, item.job.model, item.job.input, null));

        self.lock.lockUncancelable(self.cfg.io);
        defer self.lock.unlock(self.cfg.io);
        const now = api.nowMs(self.cfg.io);
        if (reply == .http) {
            const r = reply.http;
            if (r.status < 300) {
                if (std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{})) |p| {
                    if (api.getString(p, "id")) |id| return self.claim(i, id);
                } else |_| {}
            } else if (r.status == 429) {
                try self.append(.{ .t = .void, .k = item.job.key });
                item.state = .fresh;
                item.not_before = now + @as(i64, @intCast(r.retry_after_ms orelse @as(u64, 200) << @min(item.tries, 7)));
                item.tries +|= 1;
                return;
            } else if (r.status < 500) {
                return self.fail(item, try std.fmt.allocPrint(a, "create rejected: HTTP {d}", .{r.status}));
            }
        }
        // No answer, a 5xx or an unreadable success: bought or not, ask the feed.
        item.state = .doubt;
        item.doubt_ms = now;
    }

    fn save(self: *Ledger, i: usize) !void {
        const io = self.cfg.io;
        const item = &self.items[i];
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (item.urls, 0..) |url, n| {
            const reply = exchange(self.cfg.http, a, api.downloadRequest(self.cfg, url));
            if (reply != .http or reply.http.status != 200) {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                if (reply == .http and (reply.http.status == 404 or reply.http.status == 410))
                    return self.fail(item, "output expired before download; not bought again");
                item.state = .ready;
                item.not_before = api.nowMs(io) + (@as(i64, 100) << @min(item.tries, 6));
                item.tries +|= 1;
                return;
            }
            try writeDurably(a, io, self.dir, item.job.key, n, reply.http.body);
        }
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        try self.append(.{ .t = .done, .k = item.job.key });
        item.state = .done;
    }

    // ---- the feed: progress and recovery -----------------------------------

    fn scanFeed(self: *Ledger) !void {
        const io = self.cfg.io;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const started = api.nowMs(io);

        // Read back to the oldest purchase that is still open.
        var oldest: i64 = std.math.maxInt(i64);
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            for (self.items) |item| switch (item.state) {
                .doubt, .running => oldest = @min(oldest, item.intent_ms),
                else => {},
            };
        }
        if (oldest == std.math.maxInt(i64)) return;
        const horizon = oldest + self.clock_offset_ms - self.opt.skew_ms;

        const seen = try a.alloc(bool, self.items.len);
        @memset(seen, false);
        const contested = try a.alloc(bool, self.items.len);
        @memset(contested, false);
        var url: []const u8 = try std.fmt.allocPrint(a, "{s}/predictions", .{self.cfg.base_url});
        pages: while (true) {
            const reply = exchange(self.cfg.http, a, try api.getRequest(a, self.cfg, url));
            if (reply != .http or reply.http.status != 200) return; // next tick retries; an incomplete scan proves nothing
            const page = std.json.parseFromSliceLeaky(std.json.Value, a, reply.http.body, .{}) catch return;
            const results = if (page == .object) page.object.get("results") orelse return else return;
            if (results != .array) return;
            for (results.array.items) |p| {
                const id = api.getString(p, "id") orelse return;
                const created = api.parseIso(api.getString(p, "created_at") orelse return) orelse return;
                if (created < horizon) break :pages;
                try self.observe(id, created, p, seen, contested);
            }
            url = api.getString(page, "next") orelse break;
        }

        // Running jobs that the feed did not list are asked for by ID.
        for (self.items, seen) |*item, was_seen| {
            self.lock.lockUncancelable(io);
            const ask = item.state == .running and !was_seen and started - item.intent_ms > self.opt.settle_ms;
            self.lock.unlock(io);
            if (!ask) continue;
            const one = try std.fmt.allocPrint(a, "{s}/predictions/{s}", .{ self.cfg.base_url, item.id });
            const reply = exchange(self.cfg.http, a, try api.getRequest(a, self.cfg, one));
            if (reply != .http or reply.http.status != 200) continue;
            const p = std.json.parseFromSliceLeaky(std.json.Value, a, reply.http.body, .{}) catch continue;
            try self.observe(item.id, item.intent_ms, p, seen, contested);
        }

        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (self.items, contested) |*item, c| {
            if (item.state != .doubt or c or started < item.doubt_ms + self.opt.settle_ms) continue;
            try self.append(.{ .t = .void, .k = item.job.key });
            item.state = .fresh;
        }
    }

    fn observe(self: *Ledger, id: []const u8, created: i64, p: std.json.Value, seen: []bool, contested: []bool) !void {
        self.lock.lockUncancelable(self.cfg.io);
        defer self.lock.unlock(self.cfg.io);
        const i = self.by_id.get(id) orelse blk: {
            for (self.items, 0..) |item, i| {
                if (item.state != .doubt or created < item.intent_ms + self.clock_offset_ms - self.opt.skew_ms) continue;
                if (!sameRequest(item.job, p)) continue;
                // An identical create still awaiting its response may own this entry.
                if (self.identicalPosting(item.job)) {
                    contested[i] = true;
                    return;
                }
                try self.claim(i, id);
                self.summary.adopted += 1;
                break :blk i;
            }
            return;
        };
        if (i == std.math.maxInt(usize)) return;
        seen[i] = true;
        const item = &self.items[i];
        if (item.state != .running) return;
        switch (api.phase(p)) {
            .running => {},
            .failed => try self.fail(item, api.getString(p, "error") orelse "prediction failed"),
            .succeeded => {
                item.urls = try api.outputUrls(self.arena.allocator(), p);
                if (item.urls.len == 0) return self.fail(item, "prediction succeeded without output");
                item.state = .ready;
            },
        }
    }

    fn identicalPosting(self: *Ledger, job: Job) bool {
        const fp = fingerprint(job);
        for (self.items) |other| {
            if (other.state == .posting and std.mem.eql(u8, &fp, &fingerprint(other.job))) return true;
        }
        return false;
    }
};

fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 128 or key[0] == '.') return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

/// Detects a reused key; it is not a security boundary. Order of input fields matters.
fn fingerprint(job: Job) [16]u8 {
    var buf: [256]u8 = undefined;
    var h: std.Io.Writer.Hashing(std.hash.Fnv1a_64) = .initHasher(.init(), &buf);
    h.writer.print("{s}\n", .{job.model}) catch unreachable;
    std.json.Stringify.value(job.input, .{}, &h.writer) catch unreachable;
    h.writer.flush() catch unreachable;
    return std.fmt.hex(h.hasher.final());
}

/// Every field we sent must come back unchanged; the provider may add defaults.
fn sameRequest(job: Job, prediction: std.json.Value) bool {
    if (prediction != .object) return false;
    const colon = std.mem.indexOfScalar(u8, job.model, ':');
    if (colon) |c| {
        if (!std.mem.eql(u8, api.getString(prediction, "version") orelse return false, job.model[c + 1 ..])) return false;
    } else if (!std.mem.eql(u8, api.getString(prediction, "model") orelse return false, job.model)) return false;
    const theirs = prediction.object.get("input") orelse return false;
    if (theirs != .object or job.input != .object) return false;
    var it = job.input.object.iterator();
    while (it.next()) |e| if (!jsonEql(e.value_ptr.*, theirs.object.get(e.key_ptr.*) orelse return false)) return false;
    return true;
}

fn jsonEql(x: std.json.Value, y: std.json.Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .null => return true,
        .bool => |v| return v == y.bool,
        .integer => |v| return v == y.integer,
        .float => |v| return v == y.float,
        .number_string => |v| return std.mem.eql(u8, v, y.number_string),
        .string => |v| return std.mem.eql(u8, v, y.string),
        .array => |v| {
            if (v.items.len != y.array.items.len) return false;
            for (v.items, y.array.items) |p, q| if (!jsonEql(p, q)) return false;
            return true;
        },
        .object => |v| {
            if (v.count() != y.object.count()) return false;
            var it = v.iterator();
            while (it.next()) |e| if (!jsonEql(e.value_ptr.*, y.object.get(e.key_ptr.*) orelse return false)) return false;
            return true;
        },
    }
}

/// `<key>-<n>.png` appears only complete: write aside, sync, then rename.
pub fn writeDurably(a: Allocator, io: std.Io, dir: std.Io.Dir, key: []const u8, n: usize, bytes: []const u8) !void {
    const name = try std.fmt.allocPrint(a, "{s}-{d}.png", .{ key, n });
    const tmp = try std.fmt.allocPrint(a, "{s}.part", .{name});
    {
        const file = try dir.createFile(io, tmp, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }
    try dir.rename(tmp, dir, name, io);
}

fn testJob(a: Allocator, key: []const u8, model: []const u8, input: []const u8) !Job {
    return .{ .key = key, .model = model, .input = try std.json.parseFromSliceLeaky(std.json.Value, a, input, .{}) };
}

test "sameRequest ignores provider defaults and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job = try testJob(a, "k", "o/m", "{\"prompt\":\"cat\",\"seed\":7}");
    const parse = std.json.parseFromSliceLeaky;
    try std.testing.expect(sameRequest(job, try parse(std.json.Value, a, "{\"model\":\"o/m\",\"input\":{\"seed\":7,\"prompt\":\"cat\",\"steps\":4}}", .{})));
    for ([_][]const u8{
        "{\"model\":\"o/m\",\"input\":{\"seed\":8,\"prompt\":\"cat\"}}",
        "{\"model\":\"o/m\",\"input\":{\"prompt\":\"cat\"}}",
        "{\"model\":\"o/other\",\"input\":{\"seed\":7,\"prompt\":\"cat\"}}",
        "{\"model\":\"o/m\"}",
        "[]",
    }) |text| try std.testing.expect(!sameRequest(job, try parse(std.json.Value, a, text, .{})));
    const pinned = try testJob(a, "k", "o/m:abc", "{\"prompt\":\"cat\"}");
    try std.testing.expect(sameRequest(pinned, try parse(std.json.Value, a, "{\"model\":\"o/m\",\"version\":\"abc\",\"input\":{\"prompt\":\"cat\"}}", .{})));
    try std.testing.expect(!sameRequest(pinned, try parse(std.json.Value, a, "{\"model\":\"o/m\",\"version\":\"abd\",\"input\":{\"prompt\":\"cat\"}}", .{})));
}

test "replay: torn tail, unsafe keys, reused keys, corruption and the lock" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg: api.Config = .{ .base_url = "", .api_key = "", .http = undefined, .io = io, .create_timeout_ms = 1 };
    const jobs = [_]Job{ try testJob(a, "a", "o/m", "{\"seed\":1}"), try testJob(a, "b", "o/m", "{\"seed\":2}"), try testJob(a, "c", "o/m", "{\"seed\":3}") };

    const good = try std.fmt.allocPrint(a,
        \\{{"t":"intent","k":"a","ms":5,"v":"{s}"}}
        \\{{"t":"id","k":"a","v":"p1"}}
        \\{{"t":"intent","k":"b","ms":6,"v":"{s}"}}
        \\
    , .{ fingerprint(jobs[0]), fingerprint(jobs[1]) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ledger.jsonl", .data = try std.mem.concat(a, u8, &.{ good, "{\"t\":\"id\",\"k\":\"b" }) });
    {
        const l = try Ledger.open(gpa, cfg, .{}, tmp.dir, &jobs);
        defer l.close();
        try std.testing.expectEqual(State.running, l.items[0].state);
        try std.testing.expectEqual(State.doubt, l.items[1].state);
        try std.testing.expectEqual(State.fresh, l.items[2].state);
        try std.testing.expectEqual(good.len, try l.journal.length(io));
        try std.testing.expectError(error.LedgerInUse, Ledger.open(gpa, cfg, .{}, tmp.dir, &jobs));
    }
    const changed = [_]Job{try testJob(a, "a", "o/m", "{\"seed\":9}")};
    try std.testing.expectError(error.KeyReusedForDifferentInput, Ledger.open(gpa, cfg, .{}, tmp.dir, &changed));
    const escape = [_]Job{try testJob(a, "../a", "o/m", "{}")};
    try std.testing.expectError(error.InvalidJobKey, Ledger.open(gpa, cfg, .{}, tmp.dir, &escape));
    try std.testing.expectError(error.DuplicateJobKey, Ledger.open(gpa, cfg, .{}, tmp.dir, &.{ jobs[0], jobs[0] }));
    try tmp.dir.writeFile(io, .{ .sub_path = "ledger.jsonl", .data = "nonsense\n" });
    try std.testing.expectError(error.LedgerCorrupt, Ledger.open(gpa, cfg, .{}, tmp.dir, &jobs));
}
