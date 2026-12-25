//! Hume TTS wire format and the two transports compared by this experiment.
//! Field names follow the types published in Hume's own SDK (npm hume 0.16.1).
const std = @import("std");
const Io = std.Io;
const provider_utils = @import("provider-utils");
const Ledger = @import("ledger.zig").Ledger;
const Pacer = @import("pacer.zig").Pacer;
const wordCount = @import("pacer.zig").wordCount;
const Socket = @import("ws.zig").Socket;

pub const Options = struct {
    /// http or https origin, without a trailing slash.
    base_url: []const u8 = "https://api.hume.ai",
    /// Sent as a header, never in the URL, so it stays out of access logs.
    api_key: []const u8,
    voice_id: []const u8,
    description: ?[]const u8 = null,
    speed: ?f64 = null,
    extra_header: ?std.http.Header = null,

    fn headers(self: Options, buf: *[2]std.http.Header) []const std.http.Header {
        buf[0] = .{ .name = "X-Hume-Api-Key", .value = self.api_key };
        if (self.extra_header) |h| buf[1] = h else return buf[0..1];
        return buf;
    }
};

const Voice = struct { id: []const u8 };

fn stringify(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{ .emit_null_optional_fields = false });
}

const Message = struct {
    type: []const u8 = "",
    snippet_id: []const u8 = "",
    text: []const u8 = "",
    audio: []const u8 = "",
    is_last_chunk: bool = false,
    timestamp: ?struct {
        type: []const u8,
        text: []const u8,
        time: struct { begin: u32, end: u32 },
    } = null,
};

/// Routes server messages to ledger segments by snippet.
const Feeder = struct {
    gpa: std.mem.Allocator,
    ledger: *Ledger,
    /// When set, every message belongs to this segment.
    fixed: ?usize = null,
    ids: std.StringArrayHashMapUnmanaged(usize) = .empty,

    fn reset(self: *Feeder) void {
        for (self.ids.keys()) |k| self.gpa.free(k);
        self.ids.clearRetainingCapacity();
    }

    fn deinit(self: *Feeder) void {
        self.reset();
        self.ids.deinit(self.gpa);
    }

    fn segment(self: *Feeder, m: Message) !usize {
        if (self.fixed) |s| return s;
        if (self.ids.get(m.snippet_id)) |s| {
            if (m.text.len > 0) try self.ledger.setText(s, m.text);
            return s;
        }
        const id = try self.gpa.dupe(u8, m.snippet_id);
        errdefer self.gpa.free(id);
        try self.ids.put(self.gpa, id, try self.ledger.openSegment(m.text));
        return self.ids.get(id).?;
    }

    fn feed(self: *Feeder, bytes: []const u8) !void {
        const parsed = try std.json.parseFromSlice(Message, self.gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const m = parsed.value;
        if (std.mem.eql(u8, m.type, "audio")) {
            const seg = try self.segment(m);
            const dec = std.base64.standard.Decoder;
            const pcm = try self.gpa.alloc(u8, try dec.calcSizeForSlice(m.audio));
            defer self.gpa.free(pcm);
            try dec.decode(pcm, m.audio);
            try self.ledger.appendPcm(seg, pcm);
            if (m.is_last_chunk) self.ledger.finishSegment(seg);
        } else if (std.mem.eql(u8, m.type, "timestamp")) {
            const t = m.timestamp orelse return error.BadMessage;
            if (!std.mem.eql(u8, t.type, "word")) return;
            try self.ledger.appendWord(try self.segment(m), .{ .text = t.text, .begin_ms = t.time.begin, .end_ms = t.time.end });
        } else return error.BadMessage;
    }
};

/// One socket for the whole turn: text goes up while audio comes down. A dropped
/// socket is reopened and speech continues from the first word not received.
pub const Duplex = struct {
    gpa: std.mem.Allocator,
    client: *std.http.Client,
    ledger: *Ledger,
    options: Options,
    lock: Io.Mutex = .init,
    socket: ?*Socket = null,
    /// Bytes of the ledger's source text committed so far.
    sent: usize = 0,
    closing: bool = false,
    aborted: std.atomic.Value(bool) = .init(false),
    reconnects: u32 = 0,
    failure: ?anyerror = null,
    task: ?Io.Future(void) = null,

    const max_reconnects = 5;

    pub fn start(self: *Duplex) !void {
        self.socket = try self.connect();
        self.task = try self.client.io.concurrent(receiveLoop, .{self});
    }

    fn connect(self: *Duplex) !*Socket {
        const url = try std.fmt.allocPrint(self.gpa, "{s}/v0/tts/stream/input?format_type=pcm&include_timestamp_types=word&instant_mode=true&no_binary=true&version=2", .{self.options.base_url});
        defer self.gpa.free(url);
        var buf: [2]std.http.Header = undefined;
        return Socket.open(self.gpa, self.client, url, self.options.headers(&buf));
    }

    /// Commits the next `text` of the ledger's source for synthesis.
    pub fn commit(self: *Duplex, text: []const u8) !void {
        self.lock.lockUncancelable(self.client.io);
        defer self.lock.unlock(self.client.io);
        self.sent += text.len;
        // If this send fails the receive loop sees the drop and sends it again.
        if (self.socket) |s| self.sendCommit(s, text) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
    }

    fn sendCommit(self: *Duplex, s: *Socket, text: []const u8) !void {
        const body = try stringify(self.gpa, .{
            .text = text,
            .voice = Voice{ .id = self.options.voice_id },
            .description = self.options.description,
            .speed = self.options.speed,
            .flush = true,
        });
        defer self.gpa.free(body);
        try s.sendText(body);
    }

    pub fn finish(self: *Duplex) !void {
        self.lock.lockUncancelable(self.client.io);
        defer self.lock.unlock(self.client.io);
        self.closing = true;
        if (self.socket) |s| s.sendText("{\"close\":true}") catch {};
    }

    /// Stops synthesis and closes the socket.
    pub fn abort(self: *Duplex) void {
        self.aborted.store(true, .release);
        if (self.task) |*t| t.cancel(self.client.io);
        self.task = null;
        if (self.socket) |s| s.close(self.gpa);
        self.socket = null;
    }

    /// Waits until the server has delivered everything.
    pub fn deinit(self: *Duplex) void {
        if (self.task) |*t| t.await(self.client.io);
        self.task = null;
        self.abort();
    }

    fn receiveLoop(self: *Duplex) void {
        self.receiveAll() catch |err| {
            if (!self.aborted.load(.acquire)) self.failure = err;
        };
        self.ledger.finishInput();
    }

    fn receiveAll(self: *Duplex) !void {
        var feeder: Feeder = .{ .gpa = self.gpa, .ledger = self.ledger };
        defer feeder.deinit();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);
        while (true) {
            const clean = while (true) {
                const msg = self.socket.?.receive(self.gpa, &buf) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => break false,
                } orelse break true;
                try feeder.feed(msg);
            };
            if (self.aborted.load(.acquire) or (clean and self.isClosing())) return;
            feeder.reset();
            try self.reopen();
        }
    }

    fn isClosing(self: *Duplex) bool {
        self.lock.lockUncancelable(self.client.io);
        defer self.lock.unlock(self.client.io);
        return self.closing;
    }

    fn reopen(self: *Duplex) !void {
        const io = self.client.io;
        self.lock.lockUncancelable(io);
        const old = self.socket.?;
        self.socket = null;
        self.lock.unlock(io);
        old.close(self.gpa);

        const fresh = while (true) {
            if (self.reconnects == max_reconnects) return error.ConnectionLost;
            self.reconnects += 1;
            break self.connect() catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {
                    try io.sleep(.fromMilliseconds(@as(i64, 50) << @intCast(self.reconnects)), .awake);
                    continue;
                },
            };
        };
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.socket = fresh;
        const rest = try self.ledger.copySource(self.gpa, try self.ledger.resumeFrom(), self.sent);
        defer self.gpa.free(rest);
        // Send failures surface as the next receive error.
        if (wordCount(rest) > 0) self.sendCommit(fresh, rest) catch {};
        if (self.closing) fresh.sendText("{\"close\":true}") catch {};
    }
};

/// One HTTP request per committed piece of text, all in parallel.
/// A failed request is counted and its remaining words are lost.
pub const HttpSpeaker = struct {
    gpa: std.mem.Allocator,
    io: Io,
    engine: Engine,
    ledger: *Ledger,
    options: Options,
    jobs: std.ArrayList(*Job) = .empty,
    failures: std.atomic.Value(u32) = .init(0),

    pub const Engine = union(enum) {
        /// The SDK's HttpClient interface as it is today: no reuse, no cancel.
        sdk: provider_utils.HttpClient,
        /// One pooled client with keep-alive and cancellation.
        pooled: *std.http.Client,
    };

    const Job = struct {
        owner: *HttpSpeaker,
        body: []u8,
        feeder: Feeder,
        line: std.ArrayList(u8) = .empty,
        failed: bool = false,
        task: Io.Future(void) = undefined,
    };

    const path = "/v0/tts/stream/json";

    /// Opens a pooled connection ahead of the first request.
    pub fn warm(client: *std.http.Client, options: Options) !void {
        var buf: [2]std.http.Header = undefined;
        const res = try client.fetch(.{ .location = .{ .url = options.base_url }, .extra_headers = options.headers(&buf) });
        _ = res;
    }

    pub fn commit(self: *HttpSpeaker, text: []const u8) !void {
        const body = try stringify(self.gpa, .{
            .utterances = .{.{
                .text = text,
                .voice = Voice{ .id = self.options.voice_id },
                .description = self.options.description,
                .speed = self.options.speed,
            }},
            .format = .{ .type = "pcm" },
            .include_timestamp_types = .{"word"},
            .instant_mode = true,
            .split_utterances = false,
            .version = "2",
        });
        errdefer self.gpa.free(body);
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        job.* = .{ .owner = self, .body = body, .feeder = .{
            .gpa = self.gpa,
            .ledger = self.ledger,
            .fixed = try self.ledger.openSegment(text),
        } };
        try self.jobs.ensureUnusedCapacity(self.gpa, 1);
        job.task = try self.io.concurrent(run, .{job});
        self.jobs.appendAssumeCapacity(job);
    }

    pub fn finish(self: *HttpSpeaker) !void {
        self.ledger.finishInput();
    }

    pub fn abort(self: *HttpSpeaker) void {
        switch (self.engine) {
            .sdk => |c| c.cancel(),
            .pooled => for (self.jobs.items) |j| j.task.cancel(self.io),
        }
    }

    pub fn deinit(self: *HttpSpeaker) void {
        for (self.jobs.items) |j| {
            j.task.await(self.io);
            j.line.deinit(self.gpa);
            j.feeder.deinit();
            self.gpa.free(j.body);
            self.gpa.destroy(j);
        }
        self.jobs.deinit(self.gpa);
    }

    fn run(job: *Job) void {
        const self = job.owner;
        switch (self.engine) {
            .sdk => |c| runSdk(job, c),
            .pooled => |c| runPooled(job, c) catch {
                job.failed = true;
            },
        }
        if (job.failed) _ = self.failures.fetchAdd(1, .monotonic);
        self.ledger.finishSegment(job.feeder.fixed.?);
    }

    fn runPooled(job: *Job, client: *std.http.Client) !void {
        const self = job.owner;
        const url = try std.mem.concat(self.gpa, u8, &.{ self.options.base_url, path });
        defer self.gpa.free(url);
        var buf: [2]std.http.Header = undefined;
        var req = try client.request(.POST, try std.Uri.parse(url), .{
            .headers = .{ .content_type = .{ .override = "application/json" }, .accept_encoding = .omit },
            .extra_headers = self.options.headers(&buf),
            .redirect_behavior = .unhandled,
        });
        defer req.deinit();
        try req.sendBodyComplete(job.body);
        var res = try req.receiveHead(&.{});
        if (res.head.status != .ok) return error.BadStatus;
        var chunk: [16 * 1024]u8 = undefined;
        const r = res.reader(&chunk);
        while (true) {
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            try addBytes(job, r.buffered());
            r.tossBuffered();
        }
    }

    fn runSdk(job: *Job, client: provider_utils.HttpClient) void {
        const self = job.owner;
        const url = std.mem.concat(self.gpa, u8, &.{ self.options.base_url, path }) catch {
            job.failed = true;
            return;
        };
        defer self.gpa.free(url);
        var buf: [2]std.http.Header = undefined;
        var headers: [3]provider_utils.HttpClient.Header = undefined;
        headers[0] = .{ .name = "content-type", .value = "application/json" };
        const own = self.options.headers(&buf);
        for (own, headers[1..][0..own.len]) |h, *out| out.* = .{ .name = h.name, .value = h.value };
        const cb = struct {
            fn chunk(ctx: ?*anyopaque, bytes: []const u8) void {
                const j: *Job = @ptrCast(@alignCast(ctx.?));
                addBytes(j, bytes) catch {
                    j.failed = true;
                };
            }
            fn done(_: ?*anyopaque) void {}
            fn fail(ctx: ?*anyopaque, _: provider_utils.HttpClient.HttpError) void {
                const j: *Job = @ptrCast(@alignCast(ctx.?));
                j.failed = true;
            }
        };
        client.requestStreaming(.{ .method = .POST, .url = url, .headers = headers[0 .. own.len + 1], .body = job.body }, self.gpa, .{
            .on_chunk = cb.chunk,
            .on_complete = cb.done,
            .on_error = cb.fail,
            .ctx = job,
        });
    }

    /// Splits the newline-delimited JSON stream into messages.
    fn addBytes(job: *Job, bytes: []const u8) !void {
        const gpa = job.owner.gpa;
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
            try job.line.appendSlice(gpa, rest[0..i]);
            if (job.line.items.len > 0) try job.feeder.feed(job.line.items);
            job.line.clearRetainingCapacity();
            rest = rest[i + 1 ..];
        }
        try job.line.appendSlice(gpa, rest);
    }
};

/// When text is handed to the transport.
pub const Policy = enum {
    /// Everything at once, after the language model has finished.
    whole,
    /// At each sentence end.
    sentence,
    /// At sentence ends, and mid-sentence when buffered speech runs low.
    paced,
};

/// Turns language-model tokens into commits on `transport`.
pub fn Turn(comptime Transport: type) type {
    return struct {
        gpa: std.mem.Allocator,
        transport: *Transport,
        ledger: *Ledger,
        policy: Policy = .paced,
        pacer: Pacer = .{},
        pending: std.ArrayList(u8) = .empty,
        committed_words: usize = 0,
        commits: usize = 0,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.pending.deinit(self.gpa);
        }

        /// Accepts any token split, including inside words.
        pub fn token(self: *Self, text: []const u8) !void {
            try self.ledger.addSource(text);
            try self.pending.appendSlice(self.gpa, text);
            try self.tick();
        }

        /// Call between tokens too, so a stalled model cannot cause silence.
        pub fn tick(self: *Self) !void {
            const end = (std.mem.lastIndexOfAny(u8, self.pending.items, &std.ascii.whitespace) orelse return) + 1;
            const text = self.pending.items[0..end];
            const ready = switch (self.policy) {
                .whole => false,
                .sentence => (Pacer{ .min_words = std.math.maxInt(usize), .lead_ms = 0 }).shouldCommit(text, 1),
                .paced => blk: {
                    const waiting = self.committed_words -| self.ledger.spokenWords();
                    break :blk self.pacer.shouldCommit(text, self.ledger.runwayMs() + waiting * Pacer.ms_per_word);
                },
            };
            if (ready) try self.commit(end);
        }

        pub fn finish(self: *Self) !void {
            if (wordCount(self.pending.items) > 0) try self.commit(self.pending.items.len);
            try self.transport.finish();
        }

        fn commit(self: *Self, end: usize) !void {
            const text = self.pending.items[0..end];
            try self.transport.commit(text);
            self.committed_words += wordCount(text);
            self.commits += 1;
            self.pending.replaceRangeAssumeCapacity(0, end, "");
        }
    };
}

test "tokens split inside words commit whole words only" {
    const Fake = struct {
        log: std.ArrayList(u8) = .empty,
        fn commit(self: *@This(), text: []const u8) !void {
            try self.log.print(std.testing.allocator, "[{s}]", .{text});
        }
        fn finish(self: *@This()) !void {
            try self.log.appendSlice(std.testing.allocator, "END");
        }
    };
    var ledger = Ledger.init(std.testing.allocator, std.testing.io, 1000);
    defer ledger.deinit();
    var fake: Fake = .{};
    defer fake.log.deinit(std.testing.allocator);
    var turn: Turn(Fake) = .{ .gpa = std.testing.allocator, .transport = &fake, .ledger = &ledger };
    defer turn.deinit();
    for ([_][]const u8{ "The har", "bor ope", "ned before dawn", " and stayed bu", "sy. Good", "bye." }) |t| try turn.token(t);
    try turn.finish();
    try std.testing.expectEqualStrings("[The harbor opened before ][dawn and stayed busy. ][Goodbye.]END", fake.log.items);
}

test "feeder ignores phonemes and rejects unknown or malformed messages" {
    var ledger = Ledger.init(std.testing.allocator, std.testing.io, 1000);
    defer ledger.deinit();
    var f: Feeder = .{ .gpa = std.testing.allocator, .ledger = &ledger };
    defer f.deinit();
    try f.feed(
        \\{"type":"timestamp","snippet_id":"a","timestamp":{"type":"word","text":"Hi","time":{"begin":0,"end":1}}}
    );
    try f.feed(
        \\{"type":"timestamp","snippet_id":"a","timestamp":{"type":"phoneme","text":"h","time":{"begin":0,"end":1}}}
    );
    try f.feed(
        \\{"type":"audio","snippet_id":"a","text":"Hi","audio":"AQACAA==","is_last_chunk":true,"new_field":1}
    );
    try std.testing.expectEqual(1, ledger.spokenWords());
    try std.testing.expectEqual(2, ledger.runwayMs());
    try std.testing.expectError(error.BadMessage, f.feed("{\"type\":\"surprise\"}"));
    try std.testing.expect(std.meta.isError(f.feed("{")));
    try std.testing.expect(std.meta.isError(f.feed("{\"type\":\"audio\",\"audio\":\"***\"}")));
}
