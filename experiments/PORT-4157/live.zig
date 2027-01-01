//! Live, loss-aware Deepgram transcription.
//!
//! `sendAudio` only copies into a bounded buffer, so a microphone callback never
//! waits for the network. One supervisor task owns the connection. Audio stays in
//! the buffer until the server marks the words in it final; after a dropped or
//! silent connection the session redials, transcribes the backlog with one ordinary
//! POST (which is not limited to real-time speed), streams on from the last final
//! word, shifts timestamps back onto the caller's audio clock and discards words
//! already delivered. Audio that cannot be recovered is reported as a `gap`, never hidden.

const std = @import("std");
const Io = std.Io;
const ws = @import("websocket.zig");

pub const Word = struct { text: []const u8, start: f64, end: f64, confidence: f64 = 0 };

/// Slices are valid only during the callback.
pub const Event = union(enum) {
    connected: struct { attempt: u32, replay_seconds: f64 },
    disconnected: []const u8,
    /// Provisional words after the last final word. Replaces the previous interim.
    interim: []const Word,
    /// New final words, each delivered exactly once, in order.
    final: []const Word,
    /// Audio range that was never transcribed.
    gap: struct { start: f64, end: f64 },
    failed: []const u8,
};

pub const Param = struct { key: []const u8, value: []const u8 };

pub const Options = struct {
    /// ws, wss, http or https.
    url: []const u8 = "wss://api.deepgram.com/v1/listen",
    api_key: []const u8,
    model: []const u8 = "nova-2",
    /// Mono linear16.
    sample_rate: u32 = 16000,
    /// Extra query parameters; values are percent-encoded.
    params: []const Param = &.{},
    on_event: *const fn (ctx: ?*anyopaque, event: Event) void,
    ctx: ?*anyopaque = null,
    /// PEM file used instead of the system trust store.
    ca_file: ?[]const u8 = null,
    /// Replay unconfirmed audio after a reconnect. False exists for the ablation.
    replay: bool = true,
    /// Backlogs longer than this are transcribed by POST before streaming resumes.
    backfill_seconds: f64 = 1.0,
    backfill_timeout_ms: u32 = 5000,
    max_buffer_seconds: f64 = 120,
    /// Replay speed cap relative to real time.
    max_send_rate: f64 = 1.25,
    dial_timeout_ms: u32 = 5000,
    ping_interval_ms: u32 = 1000,
    /// No bytes at all from the server for this long means the link is dead.
    stall_timeout_ms: u32 = 3000,
    keepalive_ms: u32 = 4000,
    /// Ask for final words once no audio has arrived for this long (a muted caller).
    finalize_idle_ms: u32 = 1000,
    /// Give up after this long without any transcription progress while failing.
    give_up_ms: u32 = 60000,
};

pub const Result = struct {
    /// Owned by the session, valid until `deinit`.
    words: []const Word,
    /// True only if the server confirmed all audio and there was no gap.
    complete: bool,
    unconfirmed_seconds: f64,
    gap_seconds: f64,
    reconnects: u32,
    failure: ?[]const u8,
};

/// Rewinding this far when a final window had no words keeps a word that
/// straddles the window edge intact.
const silence_rewind_seconds = 1.0;
/// A backfilled word this close to the end of its window may still be growing.
const hold_back_seconds = 0.3;
const burst_seconds = 0.5;
const max_frame_bytes = 6400;

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    request_url: []const u8,
    supervisor: ?Io.Future(void) = null,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    // Everything below is guarded by `mutex`. Offsets are bytes on the caller's clock.
    audio: std.ArrayList(u8) = .empty,
    audio_start: u64 = 0,
    sent: u64 = 0,
    ended: bool = false,
    aborted: bool = false,
    done: bool = false,
    server_confirmed: bool = false,
    failure: ?[]const u8 = null,
    // Written by the reader task or, between connections, by the supervisor.
    commit: Commit = .{},
    words: std.ArrayList(Word) = .empty,
    text_arena: std.heap.ArenaAllocator,
    gap_seconds: f64 = 0,
    connections: u32 = 0,
    last_progress_ns: i96 = 0,

    pub fn open(gpa: std.mem.Allocator, io: Io, opts: Options) !*Session {
        const url = try buildUrl(gpa, opts);
        errdefer gpa.free(url);
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .opts = opts,
            .request_url = url,
            .text_arena = .init(gpa),
            .last_progress_ns = nowNs(io),
        };
        self.supervisor = try io.concurrent(supervise, .{self});
        return self;
    }

    /// Never waits for the network.
    pub fn sendAudio(self: *Session, pcm: []const u8) error{ OutOfMemory, Finished }!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ended or self.failure != null) return error.Finished;
        self.trim(self.commit.bytes(self.opts.sample_rate));
        const cap: usize = @intCast(toBytes(self.opts.max_buffer_seconds, self.opts.sample_rate));
        try self.audio.appendSlice(self.gpa, pcm);
        if (self.audio.items.len > cap) {
            const excess = std.mem.alignForward(usize, self.audio.items.len - cap, 2);
            self.dropFront(@min(excess, self.audio.items.len));
        }
        self.cond.broadcast(self.io);
    }

    /// Ends the audio, waits until every word is final and returns the transcript.
    pub fn finish(self: *Session) Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.ended = true;
        self.cond.broadcast(self.io);
        while (!self.done) self.cond.waitUncancelable(self.io, &self.mutex);
        const pending = if (self.server_confirmed) 0 else self.seconds(self.total() - @min(self.total(), self.commit.bytes(self.opts.sample_rate)));
        return .{
            .words = self.words.items,
            .complete = self.server_confirmed and self.gap_seconds == 0,
            .unconfirmed_seconds = pending,
            .gap_seconds = self.gap_seconds,
            .reconnects = self.connections -| 1,
            .failure = self.failure,
        };
    }

    pub fn deinit(self: *Session) void {
        self.mutex.lockUncancelable(self.io);
        self.aborted = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.supervisor) |*f| f.await(self.io);
        const gpa = self.gpa;
        self.audio.deinit(gpa);
        self.words.deinit(gpa);
        self.text_arena.deinit();
        gpa.free(self.request_url);
        gpa.destroy(self);
    }

    fn total(self: *const Session) u64 {
        return self.audio_start + self.audio.items.len;
    }

    fn seconds(self: *const Session, bytes: u64) f64 {
        return @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(2 * self.opts.sample_rate));
    }

    /// Drops confirmed audio, amortised so that appends stay cheap.
    fn trim(self: *Session, confirmed: u64) void {
        if (confirmed <= self.audio_start) return;
        const n: usize = @intCast(@min(confirmed - self.audio_start, self.audio.items.len));
        if (n * 2 >= self.audio.items.len) self.dropFront(n);
    }

    fn dropFront(self: *Session, n: usize) void {
        const rest = self.audio.items.len - n;
        std.mem.copyForwards(u8, self.audio.items[0..rest], self.audio.items[n..]);
        self.audio.shrinkRetainingCapacity(rest);
        self.audio_start += n;
    }

    fn emit(self: *Session, event: Event) void {
        self.opts.on_event(self.opts.ctx, event);
    }

    fn supervise(self: *Session) void {
        const reason = self.runConnections();
        self.mutex.lockUncancelable(self.io);
        self.failure = reason;
        const aborted = self.aborted;
        self.mutex.unlock(self.io);
        if (reason) |r| if (!aborted) self.emit(.{ .failed = r });
        self.mutex.lockUncancelable(self.io);
        self.done = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    /// Returns null once the server has confirmed everything, else why it stopped.
    fn runConnections(self: *Session) ?[]const u8 {
        var backoff_ms: u32 = 100;
        var attempt: u32 = 0;
        var failing_since: ?i96 = null;
        while (true) {
            if (self.isAborted()) return "aborted";
            attempt += 1;
            const progress_before = self.last_progress_ns;
            const started = nowNs(self.io);
            const why: []const u8 = blk: {
                const conn = self.dial() catch |err| switch (err) {
                    error.Rejected => return "server rejected the request; check the API key and options",
                    error.ConcurrencyUnavailable => return "the Io implementation has no concurrency",
                    else => break :blk @errorName(err),
                };
                defer conn.destroy();
                self.claimGap();
                // Failure is harmless: the same audio is then replayed over the socket.
                if (self.opts.replay) self.backfill() catch {};
                const why = self.serve(conn, attempt);
                if (self.server_confirmed) return null;
                if (conn.permanent) return why;
                break :blk why;
            };
            if (self.isAborted()) return "aborted";
            self.emit(.{ .disconnected = why });
            const now = nowNs(self.io);
            // A muted caller gets no results, so a long-lived connection also counts.
            if (self.last_progress_ns != progress_before or now - started > msToNs(10_000)) {
                backoff_ms = 100;
                attempt = 0;
                failing_since = now;
            } else if (now - (failing_since orelse started) > msToNs(self.opts.give_up_ms)) {
                return "no transcription progress before the give-up deadline";
            } else if (failing_since == null) failing_since = started;
            self.pause(backoff_ms);
            backoff_ms = @min(backoff_ms * 2, 2000);
        }
    }

    fn isAborted(self: *Session) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.aborted;
    }

    fn pause(self: *Session, ms: u32) void {
        const until = nowNs(self.io) + msToNs(ms);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.aborted and nowNs(self.io) < until) self.waitLocked(20);
    }

    fn waitLocked(self: *Session, ms: u32) void {
        self.cond.waitTimeout(self.io, &self.mutex, after(ms)) catch {};
    }

    const DialError = error{ Rejected, DialTimeout, UpgradeFailed, ConcurrencyUnavailable, ConnectFailed, OutOfMemory };

    fn dial(self: *Session) DialError!*Conn {
        var finished: Io.Event = .unset;
        var task = self.io.concurrent(dialTask, .{ self, &finished }) catch return error.ConcurrencyUnavailable;
        const deadline = nowNs(self.io) + msToNs(self.opts.dial_timeout_ms);
        while (true) {
            finished.waitTimeout(self.io, after(50)) catch {
                if (nowNs(self.io) < deadline and !self.isAborted()) continue;
                if (task.cancel(self.io)) |conn| conn.destroy() else |_| {}
                return error.DialTimeout;
            };
            return task.await(self.io);
        }
    }

    /// Reports audio that left the buffer before it was transcribed.
    fn claimGap(self: *Session) void {
        self.mutex.lockUncancelable(self.io);
        const from = self.commit.seconds;
        const lost = self.opts.replay and self.commit.bytes(self.opts.sample_rate) < self.audio_start;
        if (lost) {
            self.commit.seconds = self.seconds(self.audio_start);
            self.gap_seconds += self.commit.seconds - from;
        }
        const to = self.commit.seconds;
        self.mutex.unlock(self.io);
        if (lost) self.emit(.{ .gap = .{ .start = from, .end = to } });
    }

    fn backfill(self: *Session) !void {
        self.mutex.lockUncancelable(self.io);
        const from = self.commit.bytes(self.opts.sample_rate);
        const to = self.total();
        const wanted = from >= self.audio_start and self.seconds(to - @min(to, from)) >= self.opts.backfill_seconds;
        const copy = if (wanted) self.gpa.dupe(u8, self.audio.items[@intCast(from - self.audio_start)..]) else error.NotNeeded;
        self.mutex.unlock(self.io);
        const pcm = try copy;
        defer self.gpa.free(pcm);

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var finished: Io.Event = .unset;
        var task = try self.io.concurrent(backfillTask, .{ self, arena.allocator(), pcm, &finished });
        const deadline = nowNs(self.io) + msToNs(self.opts.backfill_timeout_ms);
        const heard = while (true) {
            finished.waitTimeout(self.io, after(50)) catch {
                if (nowNs(self.io) < deadline and !self.isAborted()) continue;
                break try task.cancel(self.io);
            };
            break try task.await(self.io);
        };
        const window_end = self.seconds(to);
        const words = try shift(arena.allocator(), heard, self.seconds(from));
        var n = words.len;
        while (n > 0 and words[n - 1].end > window_end - hold_back_seconds) n -= 1;
        // With only a growing word there is nothing to commit yet.
        if (n > 0 or words.len == 0) try self.deliverFinal(words[0..n], window_end);
    }

    fn backfillTask(self: *Session, arena: std.mem.Allocator, pcm: []const u8, finished: *Io.Event) anyerror![]const HeardWord {
        defer finished.set(self.io);
        var client: std.http.Client = .{ .allocator = self.gpa, .io = self.io };
        defer client.deinit();
        try trustOnly(&client, self.opts.ca_file);
        var body: std.Io.Writer.Allocating = .init(arena);
        const reply = try client.fetch(.{
            .location = .{ .url = self.request_url },
            .method = .POST,
            .payload = pcm,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = .{ .override = try std.fmt.allocPrint(arena, "Token {s}", .{self.opts.api_key}) },
                .content_type = .{ .override = "audio/raw" },
            },
            .response_writer = &body.writer,
        });
        if (reply.status != .ok) return error.BackfillRejected;
        const parsed = try std.json.parseFromSliceLeaky(Prerecorded, arena, body.written(), .{ .ignore_unknown_fields = true });
        if (parsed.results.channels.len == 0 or parsed.results.channels[0].alternatives.len == 0) return &.{};
        return parsed.results.channels[0].alternatives[0].words;
    }

    /// Records and emits the words that were not delivered before.
    fn deliverFinal(self: *Session, words: []const Word, window_end: f64) !void {
        self.mutex.lockUncancelable(self.io);
        const fresh = self.commit.fresh(words);
        {
            errdefer self.mutex.unlock(self.io);
            try self.words.ensureUnusedCapacity(self.gpa, fresh.len);
            for (fresh) |w| {
                var kept = w;
                kept.text = try self.text_arena.allocator().dupe(u8, w.text);
                self.words.appendAssumeCapacity(kept);
            }
        }
        self.commit.advance(fresh, window_end);
        self.last_progress_ns = nowNs(self.io);
        self.mutex.unlock(self.io);
        if (fresh.len > 0) self.emit(.{ .final = fresh });
    }

    fn dialTask(self: *Session, finished: *Io.Event) DialError!*Conn {
        defer finished.set(self.io);
        return Conn.connect(self);
    }

    /// Runs one connection to its end and returns why it ended.
    fn serve(self: *Session, conn: *Conn, attempt: u32) []const u8 {
        self.claimGap();
        self.mutex.lockUncancelable(self.io);
        self.connections += 1;
        const resume_here = self.opts.replay or self.connections == 1;
        const from = if (resume_here) self.commit.bytes(self.opts.sample_rate) else self.total();
        self.sent = from;
        conn.base_seconds = self.seconds(from);
        const replay = self.seconds(self.total() - from);
        self.mutex.unlock(self.io);
        self.emit(.{ .connected = .{ .attempt = attempt, .replay_seconds = replay } });

        conn.last_rx_ms.store(nowMs(self.io), .monotonic);
        var reader = self.io.concurrent(readLoop, .{ self, conn }) catch return "no concurrency";
        var writer = self.io.concurrent(writeLoop, .{ self, conn }) catch {
            conn.shutdown();
            reader.await(self.io);
            return "no concurrency";
        };
        self.mutex.lockUncancelable(self.io);
        while (conn.ended == null and !self.aborted) {
            if (nowMs(self.io) - conn.last_rx_ms.load(.monotonic) > self.opts.stall_timeout_ms) {
                conn.ended = "connection stalled";
                break;
            }
            self.waitLocked(50);
        }
        const why = conn.ended orelse "aborted";
        conn.ended = why;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        conn.shutdown();
        reader.await(self.io);
        writer.await(self.io);
        return why;
    }

    fn end(self: *Session, conn: *Conn, why: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (conn.ended == null) conn.ended = why;
        self.cond.broadcast(self.io);
    }

    fn writeLoop(self: *Session, conn: *Conn) void {
        var chunk: [max_frame_bytes]u8 = undefined;
        const bps: f64 = @floatFromInt(2 * self.opts.sample_rate);
        var tokens: f64 = burst_seconds * bps;
        var refilled = nowNs(self.io);
        var last_ping = refilled;
        var last_data = refilled;
        // Null when everything sent so far has been finalized.
        var last_audio: ?i96 = null;
        while (true) {
            const Action = union(enum) { audio: usize, ping, pong: []const u8, keepalive, finalize, close };
            const action: Action = next: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (true) {
                    if (conn.ended != null) return;
                    const now = nowNs(self.io);
                    const dt = @as(f64, @floatFromInt(now - refilled)) / 1e9;
                    refilled = now;
                    tokens = @min(burst_seconds * bps, tokens + dt * bps * self.opts.max_send_rate);
                    if (conn.pong_len) |n| {
                        @memcpy(chunk[0..n], conn.pong[0..n]);
                        conn.pong_len = null;
                        break :next .{ .pong = chunk[0..n] };
                    }
                    if (now - last_ping >= msToNs(self.opts.ping_interval_ms)) {
                        last_ping = now;
                        break :next .ping;
                    }
                    if (self.sent < self.audio_start) {
                        // The buffer overflowed. Skipping would shift every later timestamp.
                        conn.ended = "audio buffer overflow";
                        self.cond.broadcast(self.io);
                        return;
                    }
                    const allowed: usize = @as(usize, @intFromFloat(tokens)) & ~@as(usize, 1);
                    const n: usize = @min(self.total() - self.sent, @min(chunk.len, allowed));
                    if (n > 0) {
                        @memcpy(chunk[0..n], self.audio.items[@intCast(self.sent - self.audio_start)..][0..n]);
                        self.sent += n;
                        tokens -= @floatFromInt(n);
                        last_data = now;
                        last_audio = now;
                        break :next .{ .audio = n };
                    }
                    if (self.ended and self.sent == self.total() and !conn.close_sent) {
                        conn.close_sent = true;
                        break :next .close;
                    }
                    if (last_audio != null and self.sent == self.total() and now - last_audio.? >= msToNs(self.opts.finalize_idle_ms)) {
                        last_audio = null;
                        break :next .finalize;
                    }
                    if (now - last_data >= msToNs(self.opts.keepalive_ms)) {
                        last_data = now;
                        break :next .keepalive;
                    }
                    self.waitLocked(20);
                }
            };
            (switch (action) {
                .audio => |n| conn.write(.binary, chunk[0..n]),
                .ping => conn.write(.ping, ""),
                .pong => |data| conn.write(.pong, data),
                .keepalive => conn.write(.text, "{\"type\":\"KeepAlive\"}"),
                .finalize => conn.write(.text, "{\"type\":\"Finalize\"}"),
                .close => conn.write(.text, "{\"type\":\"CloseStream\"}"),
            }) catch return self.end(conn, "write failed");
        }
    }

    fn readLoop(self: *Session, conn: *Conn) void {
        var decoder: ws.Decoder = .{ .gpa = self.gpa };
        defer decoder.deinit();
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        while (true) {
            const msg = decoder.next(&conn.inbound) catch |err| return self.end(conn, switch (err) {
                error.EndOfStream, error.ReadFailed => "connection lost",
                else => @errorName(err),
            });
            conn.last_rx_ms.store(nowMs(self.io), .monotonic);
            switch (msg.op) {
                .ping => {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    @memcpy(conn.pong[0..msg.data.len], msg.data);
                    conn.pong_len = msg.data.len;
                    self.cond.broadcast(self.io);
                },
                .close => {
                    const code = if (msg.data.len >= 2) std.mem.readInt(u16, msg.data[0..2], .big) else 1005;
                    self.mutex.lockUncancelable(self.io);
                    // 1008 is Deepgram's "cannot decode this audio": retrying cannot help.
                    if (code == 1008) conn.permanent = true;
                    if (code == 1000 and conn.close_sent) self.server_confirmed = true;
                    self.mutex.unlock(self.io);
                    return self.end(conn, if (code == 1008) "server cannot decode the audio" else "closed by server");
                },
                .text => {
                    _ = arena.reset(.retain_capacity);
                    self.handleText(conn, arena.allocator(), msg.data) catch |err| return self.end(conn, @errorName(err));
                    if (self.server_confirmed) return self.end(conn, "complete");
                },
                else => {},
            }
        }
    }

    fn handleText(self: *Session, conn: *Conn, arena: std.mem.Allocator, json: []const u8) !void {
        const parse: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        // `channel` is an object in Results and an array elsewhere, so read the type first.
        const kind = try std.json.parseFromSliceLeaky(struct { type: []const u8 }, arena, json, parse);
        if (std.mem.eql(u8, kind.type, "Metadata")) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (conn.close_sent) self.server_confirmed = true;
            return;
        }
        if (!std.mem.eql(u8, kind.type, "Results")) return;
        const msg = try std.json.parseFromSliceLeaky(Results, arena, json, parse);
        if (msg.channel.alternatives.len == 0) return;
        const words = try shift(arena, msg.channel.alternatives[0].words, conn.base_seconds);
        if (msg.is_final) return self.deliverFinal(words, conn.base_seconds + msg.start + msg.duration);
        self.mutex.lockUncancelable(self.io);
        self.last_progress_ns = nowNs(self.io);
        const fresh = self.commit.fresh(words);
        self.mutex.unlock(self.io);
        self.emit(.{ .interim = fresh });
    }
};

const HeardWord = struct {
    word: []const u8,
    start: f64,
    end: f64,
    confidence: f64 = 0,
    punctuated_word: ?[]const u8 = null,
};

const Channel = struct { alternatives: []const struct { words: []const HeardWord = &.{} } };

const Prerecorded = struct { results: struct { channels: []const Channel } };

fn shift(arena: std.mem.Allocator, heard: []const HeardWord, base: f64) ![]const Word {
    const words = try arena.alloc(Word, heard.len);
    for (words, heard) |*w, h| w.* = .{
        .text = h.punctuated_word orelse h.word,
        .start = h.start + base,
        .end = h.end + base,
        .confidence = h.confidence,
    };
    return words;
}

fn trustOnly(client: *std.http.Client, ca_file: ?[]const u8) !void {
    const path = ca_file orelse return;
    const now = Io.Clock.real.now(client.io);
    try client.ca_bundle.addCertsFromFilePath(client.allocator, client.io, now, Io.Dir.cwd(), path);
    client.now = now;
}

const Results = struct {
    start: f64,
    duration: f64,
    is_final: bool = false,
    channel: Channel,
};

/// The point up to which the transcript is final, on the caller's audio clock.
pub const Commit = struct {
    last_word_end: f64 = 0,
    seconds: f64 = 0,

    /// Words not delivered yet. The midpoint test tolerates replayed words whose
    /// edges moved a little.
    pub fn fresh(c: Commit, words: []const Word) []const Word {
        for (words, 0..) |w, i| if ((w.start + w.end) / 2 >= c.last_word_end) return words[i..];
        return words[words.len..];
    }

    pub fn advance(c: *Commit, words: []const Word, window_end: f64) void {
        if (words.len > 0) {
            c.last_word_end = @max(c.last_word_end, words[words.len - 1].end);
            c.seconds = @max(c.seconds, c.last_word_end);
        } else c.seconds = @max(c.seconds, window_end - silence_rewind_seconds);
    }

    pub fn bytes(c: Commit, sample_rate: u32) u64 {
        return toBytes(c.seconds, sample_rate);
    }
};

const Conn = struct {
    session: *Session,
    client: std.http.Client,
    http: std.http.Client.Request,
    base_seconds: f64 = 0,
    /// What the reader task reads after the upgrade.
    inbound: Io.Reader = undefined,
    inbound_buffer: [4096]u8 = undefined,
    /// std's TLS client is not safe for one reader plus one writer: a server key
    /// update makes the read path replace the write key.
    tls_mutex: Io.Mutex = .init,
    last_rx_ms: std.atomic.Value(i64) = .init(0),
    // Guarded by the session mutex.
    ended: ?[]const u8 = null,
    close_sent: bool = false,
    permanent: bool = false,
    pong: [125]u8 = undefined,
    pong_len: ?usize = null,

    fn connect(s: *Session) Session.DialError!*Conn {
        const c = try s.gpa.create(Conn);
        errdefer s.gpa.destroy(c);
        c.* = .{ .session = s, .client = .{ .allocator = s.gpa, .io = s.io }, .http = undefined };
        c.inbound = .{ .vtable = &.{ .stream = streamInbound }, .buffer = &c.inbound_buffer, .seek = 0, .end = 0 };
        errdefer c.client.deinit();
        trustOnly(&c.client, s.opts.ca_file) catch return error.ConnectFailed;
        const uri = std.Uri.parse(s.request_url) catch return error.Rejected;
        var nonce: [16]u8 = undefined;
        s.io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        const auth = try std.fmt.allocPrint(s.gpa, "Token {s}", .{s.opts.api_key});
        defer s.gpa.free(auth);
        c.http = c.client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .authorization = .{ .override = auth }, .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .extra_headers = &.{
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Sec-WebSocket-Version", .value = "13" },
                .{ .name = "Sec-WebSocket-Key", .value = &key },
            },
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ConnectFailed,
        };
        errdefer {
            c.http.connection.?.closing = true;
            c.http.reader.state = .closing;
            c.http.deinit();
        }
        c.http.sendBodiless() catch return error.ConnectFailed;
        const response = c.http.receiveHead(&.{}) catch return error.UpgradeFailed;
        const status = response.head.status;
        if (status != .switching_protocols) return switch (@backingInt(status)) {
            408, 425, 429 => error.UpgradeFailed,
            300...407, 409...424, 426...428, 430...499 => error.Rejected,
            else => error.UpgradeFailed,
        };
        const want = ws.acceptKey(&key);
        var headers = response.head.iterateHeaders();
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept") and std.mem.eql(u8, h.value, &want)) return c;
        }
        return error.UpgradeFailed;
    }

    fn write(c: *Conn, op: ws.Opcode, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        c.session.io.random(&mask);
        const connection = c.http.connection.?;
        c.tls_mutex.lockUncancelable(c.session.io);
        defer c.tls_mutex.unlock(c.session.io);
        try ws.writeFrame(connection.writer(), op, payload, mask);
        try connection.flush();
    }

    /// Waits for a whole TLS record without the lock, then decrypts it with the
    /// lock, so an idle server never blocks outgoing audio.
    fn streamInbound(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const c: *Conn = @alignCast(@fieldParentPtr("inbound", r));
        const connection = c.http.connection.?;
        const plain = connection.reader();
        if (connection.protocol == .tls) {
            const raw = &connection.stream_reader.interface;
            while (plain.bufferedLen() == 0) {
                const header = try raw.peek(std.crypto.tls.record_header_len);
                const len = std.mem.readInt(u16, header[3..5], .big);
                if (len > std.crypto.tls.max_ciphertext_len) return error.ReadFailed;
                try raw.fill(header.len + len);
                c.tls_mutex.lockUncancelable(c.session.io);
                defer c.tls_mutex.unlock(c.session.io);
                try plain.fillMore();
            }
        }
        return plain.stream(w, limit);
    }

    fn shutdown(c: *Conn) void {
        c.http.connection.?.stream_reader.stream.shutdown(c.session.io, .both) catch {};
    }

    fn destroy(c: *Conn) void {
        c.http.connection.?.closing = true;
        c.http.reader.state = .closing;
        c.http.deinit();
        c.client.deinit();
        c.session.gpa.destroy(c);
    }
};

/// Caller owns the result.
pub fn buildUrl(gpa: std.mem.Allocator, opts: Options) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    writeUrl(w, opts) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeUrl(w: *std.Io.Writer, opts: Options) !void {
    try w.print("{s}?encoding=linear16&channels=1&interim_results=true&sample_rate={d}", .{ opts.url, opts.sample_rate });
    try writeParam(w, .{ .key = "model", .value = opts.model });
    for (opts.params) |p| try writeParam(w, p);
}

fn writeParam(w: *std.Io.Writer, p: Param) !void {
    try w.writeByte('&');
    try std.Uri.Component.percentEncode(w, p.key, isUnreserved);
    try w.writeByte('=');
    try std.Uri.Component.percentEncode(w, p.value, isUnreserved);
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

fn toBytes(secs: f64, sample_rate: u32) u64 {
    return 2 * @as(u64, @intFromFloat(@round(@max(secs, 0) * @as(f64, @floatFromInt(sample_rate)))));
}

fn msToNs(ms: u32) i96 {
    return @as(i96, ms) * std.time.ns_per_ms;
}

fn nowNs(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}

fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(nowNs(io), std.time.ns_per_ms));
}

pub fn after(ms: u32) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

const testing = std.testing;

fn ignoreEvent(_: ?*anyopaque, _: Event) void {}

test "query values are percent-encoded" {
    const url = try buildUrl(testing.allocator, .{ .api_key = "k", .on_event = ignoreEvent, .params = &.{
        .{ .key = "keywords", .value = "R&D budget:2" },
        .{ .key = "search", .value = "caf\xc3\xa9" },
    } });
    defer testing.allocator.free(url);
    try testing.expect(std.mem.endsWith(u8, url, "&model=nova-2&keywords=R%26D%20budget%3A2&search=caf%C3%A9"));
}

test "replayed words are delivered once even if their edges move" {
    var c: Commit = .{};
    c.advance(&.{ .{ .text = "a", .start = 0.1, .end = 0.4 }, .{ .text = "b", .start = 0.5, .end = 0.8 } }, 1.0);
    const again = c.fresh(&.{
        .{ .text = "b", .start = 0.52, .end = 0.83 },
        .{ .text = "b", .start = 0.88, .end = 1.2 },
    });
    try testing.expectEqual(1, again.len);
    try testing.expectEqual(0.88, again[0].start);
}

test "commit stops at the last word, and rewinds inside silence" {
    var c: Commit = .{};
    c.advance(&.{.{ .text = "a", .start = 0.1, .end = 0.4 }}, 5.0);
    try testing.expectEqual(0.4, c.seconds);
    c.advance(&.{}, 9.0);
    try testing.expectEqual(8.0, c.seconds);
    c.advance(&.{}, 3.0);
    try testing.expectEqual(8.0, c.seconds);
    try testing.expectEqual(8 * 32000, c.bytes(16000));
}

const unreachable_server: Options = .{ .url = "http://127.0.0.1:1/v1/listen", .api_key = "k", .on_event = ignoreEvent };

test "a session can be closed while it is still trying to connect" {
    const s = try Session.open(testing.allocator, testing.io, unreachable_server);
    try s.sendAudio(&@as([640]u8, @splat(0)));
    s.deinit();
}

test "an unreachable server ends in an incomplete result, not a hang" {
    var opts = unreachable_server;
    opts.give_up_ms = 300;
    opts.max_buffer_seconds = 1;
    const s = try Session.open(testing.allocator, testing.io, opts);
    defer s.deinit();
    const second: [32000]u8 = @splat(0);
    for (0..3) |_| try s.sendAudio(&second);
    try testing.expect(s.audio.items.len <= 32000);
    const r = s.finish();
    try testing.expect(!r.complete);
    try testing.expect(r.failure != null);
    try testing.expectError(error.Finished, s.sendAudio(&second));
}
