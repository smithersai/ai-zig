const std = @import("std");
const HttpClient = @import("provider-utils").HttpClient;
const Journal = @import("journal.zig").Journal;
const timeline = @import("timeline.zig");
const http = @import("http.zig");
const ws = @import("ws.zig");

/// A caption update. Slices are valid only during the callback. Replace any
/// earlier caption with the same `id`; `is_final` ones will not change again.
pub const Caption = struct {
    id: []const u8,
    text: []const u8,
    start: f64,
    end: f64,
    is_final: bool,
};

pub const Options = struct {
    base_url: []const u8,
    api_key: []const u8,
    sample_rate: u32 = 16_000,
    /// Called on the network thread; must not block or call `finish`.
    on_caption: *const fn (ctx: ?*anyopaque, caption: Caption) void,
    ctx: ?*anyopaque = null,
    /// Longest outage survivable without refusing audio: 60 s of 16 kHz mono.
    journal_bytes: usize = 60 * 32_000,
    /// Unacknowledged bytes allowed on the wire.
    window_bytes: usize = 64 * 1024,
    /// Reconnect when audio is in flight and no acknowledgement arrives.
    stall_ms: i64 = 2_000,
    handshake_ms: i64 = 5_000,
    /// Give up after this long without an open connection.
    max_outage_ms: i64 = 60_000,
    /// PEM bundle to trust instead of the system roots (tests, private CAs).
    ca_file: ?[]const u8 = null,
    /// Negative controls for the benchmark. Leave enabled.
    replay: bool = true,
    realign: bool = true,
};

pub const Stats = struct {
    connects: u32 = 0,
    stalls: u32 = 0,
    duplicated_bytes: u64 = 0,
    lost_bytes: u64 = 0,
    peak_journal: usize = 0,
};

/// Live transcription session. `pushAudio` never touches the network, so it is
/// safe to call from a capture loop. Must not move after `start`.
pub const LiveSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    arena: std.heap.ArenaAllocator,
    id: []const u8 = "",
    url: []const u8 = "",
    thread: ?std.Thread = null,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    // Everything below is guarded by `mutex`.
    journal: Journal,
    timeline: timeline.Timeline = .{},
    sent: u64 = 0,
    /// Set until the first acknowledgement of a replay reveals the overlap.
    replaying: bool = false,
    progress_ms: i64 = 0,
    stopping: bool = false,
    stop_sent: bool = false,
    abort: bool = false,
    done: bool = false,
    failure: ?anyerror = null,
    stats: Stats = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !LiveSession {
        return .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .arena = .init(allocator),
            .journal = try .init(allocator, options.journal_bytes),
        };
    }

    /// Stops the network thread if `finish` was not reached.
    pub fn deinit(self: *LiveSession) void {
        self.lock();
        self.abort = true;
        self.cond.broadcast(self.io);
        self.unlock();
        if (self.thread) |t| t.join();
        self.journal.deinit(self.allocator);
        self.timeline.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Create the remote session and start streaming in the background.
    pub fn start(self: *LiveSession, client: HttpClient) !void {
        const a = self.arena.allocator();
        const o = self.options;
        const body = try std.json.Stringify.valueAlloc(a, .{
            .encoding = "wav/pcm",
            .bit_depth = 16,
            .sample_rate = o.sample_rate,
            .channels = 1,
            .messages_config = .{
                .receive_partial_transcripts = true,
                .receive_final_transcripts = true,
                .receive_acknowledgments = true,
            },
        }, .{});
        const endpoint = try std.fmt.allocPrint(a, "{s}/v2/live", .{o.base_url});
        const reply = try http.send(client, a, .POST, endpoint, o.api_key, "application/json", body);
        if (reply.status / 100 != 2) return error.SessionRejected;
        const created = try std.json.parseFromSliceLeaky(struct { id: []const u8, url: []const u8 }, a, reply.body, .{ .ignore_unknown_fields = true });
        self.id = created.id;
        self.url = created.url;
        self.thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, supervise, .{self});
    }

    /// Journal captured audio. `JournalFull` means the outage outlasted the
    /// journal: nothing was stored and the caller decides what to do.
    pub fn pushAudio(self: *LiveSession, bytes: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (self.failure) |err| return err;
        if (self.stopping or self.done) return error.SessionEnded;
        try self.journal.push(bytes);
        self.stats.peak_journal = @max(self.stats.peak_journal, self.journal.len());
        self.cond.broadcast(self.io);
    }

    /// Flush the journal, stop the recording, and fetch the authoritative
    /// transcript, which also covers captions emitted while disconnected.
    /// The result is owned by the session.
    pub fn finish(self: *LiveSession, client: HttpClient) !http.Transcript {
        self.lock();
        self.stopping = true;
        self.cond.broadcast(self.io);
        while (!self.done and self.failure == null) self.cond.waitUncancelable(self.io, &self.mutex);
        const failure = self.failure;
        self.unlock();
        if (failure) |err| return err;
        const a = self.arena.allocator();
        const url = try std.fmt.allocPrint(a, "{s}/v2/live/{s}", .{ self.options.base_url, self.id });
        const t = try http.pollTranscript(client, a, self.io, url, self.options.api_key, 100, 600);
        // The network thread has finished, so the timeline no longer changes.
        var words: std.ArrayList(timeline.Word) = .empty;
        for (t.utterances) |u| try words.appendSlice(a, u.words);
        const bytes_per_second: f64 = @floatFromInt(self.options.sample_rate * 2);
        const unique = try self.timeline.dedupe(a, words.items, bytes_per_second) orelse return t;
        var text: std.ArrayList(u8) = .empty;
        for (unique, 0..) |w, i| {
            if (i > 0) try text.append(a, ' ');
            try text.appendSlice(a, std.mem.trim(u8, w.word, " "));
        }
        const whole = try a.alloc(http.Utterance, 1);
        whole[0] = .{
            .text = text.items,
            .start = if (unique.len > 0) unique[0].start else 0,
            .end = if (unique.len > 0) unique[unique.len - 1].end else 0,
            .words = unique,
        };
        return .{ .text = text.items, .utterances = whole };
    }

    pub fn getStats(self: *LiveSession) Stats {
        self.lock();
        defer self.unlock();
        var s = self.stats;
        s.duplicated_bytes = self.timeline.duplicated;
        s.lost_bytes += self.timeline.lost;
        return s;
    }

    fn lock(self: *LiveSession) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *LiveSession) void {
        self.mutex.unlock(self.io);
    }

    fn nowMs(self: *LiveSession) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    /// Wait on the condition for at most `ms`; the caller holds the mutex.
    fn waitMs(self: *LiveSession, ms: i64) void {
        self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch {};
    }

    /// One link per connection attempt. The supervisor owns the deadlines, so
    /// a peer that goes silent without closing cannot hang the session.
    fn supervise(self: *LiveSession) void {
        var last_open = self.nowMs();
        var backoff: i64 = 50;
        while (true) {
            var link = Link{ .session = self };
            const reader = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Link.runReader, .{&link}) catch |err| return self.fail(err);
            const writer = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Link.runWriter, .{&link}) catch |err| {
                self.lock();
                link.breakLocked();
                self.unlock();
                reader.join();
                return self.fail(err);
            };

            self.lock();
            const started = self.nowMs();
            while (!link.broken) {
                self.waitMs(50);
                const now = self.nowMs();
                const late = if (link.open)
                    self.sent > self.journal.base and now - self.progress_ms > self.options.stall_ms
                else
                    now - started > self.options.handshake_ms;
                if (late and !link.broken) self.stats.stalls += 1;
                if (late or self.abort) link.breakLocked();
            }
            if (link.open) {
                last_open = self.nowMs();
                backoff = 50;
            }
            self.unlock();
            reader.join();
            writer.join();
            link.deinit();

            self.lock();
            defer self.unlock();
            if (self.abort) return;
            // After stop_recording a refused reconnect means the session is over.
            if (link.clean_close or (link.rejected and self.stop_sent)) {
                if (self.stopping) self.done = true else self.failure = error.ServerEndedSession;
            } else if (link.rejected) {
                self.failure = error.ConnectionRejected;
            } else if (self.nowMs() - last_open > self.options.max_outage_ms) {
                self.failure = error.OutageTooLong;
            }
            if (self.done or self.failure != null) return self.cond.broadcast(self.io);
            const until = self.nowMs() + backoff;
            while (!self.abort and self.nowMs() < until) self.waitMs(until - self.nowMs());
            backoff = @min(backoff * 2, 1_000);
        }
    }

    fn fail(self: *LiveSession, err: anyerror) void {
        self.lock();
        defer self.unlock();
        self.failure = err;
        self.cond.broadcast(self.io);
    }
};

/// One WebSocket connection. Reader and writer run on their own threads and
/// meet only under the session mutex.
const Link = struct {
    session: *LiveSession,
    client: std.http.Client = undefined,
    request: std.http.Client.Request = undefined,
    has_client: bool = false,
    has_request: bool = false,
    // Guarded by the session mutex.
    stream: ?std.Io.net.Stream = null,
    open: bool = false,
    broken: bool = false,
    rejected: bool = false,
    clean_close: bool = false,
    pong: [125]u8 = undefined,
    pong_len: ?usize = null,
    stop_written: bool = false,

    /// Only call after both threads have been joined.
    fn deinit(self: *Link) void {
        if (self.has_request) {
            self.request.connection.?.closing = true;
            self.request.deinit();
        }
        if (self.has_client) self.client.deinit();
    }

    /// Unblocks both threads. The descriptor stays open until `deinit`.
    fn breakLocked(self: *Link) void {
        if (!self.broken) {
            self.broken = true;
            if (self.stream) |s| s.shutdown(self.session.io, .both) catch {};
        }
        self.session.cond.broadcast(self.session.io);
    }

    fn runReader(self: *Link) void {
        const s = self.session;
        self.read() catch |err| {
            s.lock();
            defer s.unlock();
            if (err == error.Rejected) self.rejected = true;
        };
        s.lock();
        defer s.unlock();
        self.breakLocked();
    }

    fn read(self: *Link) !void {
        const s = self.session;
        const io = s.io;
        self.client = .{ .allocator = s.allocator, .io = io };
        self.has_client = true;
        if (s.options.ca_file) |path| {
            const now = std.Io.Clock.real.now(io);
            try self.client.ca_bundle.addCertsFromFilePath(s.allocator, io, now, std.Io.Dir.cwd(), path);
            self.client.now = now;
        }

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        self.request = try self.client.request(.GET, try std.Uri.parse(s.url), .{
            .redirect_behavior = .unhandled,
            .headers = .{ .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .extra_headers = &.{
                .{ .name = "upgrade", .value = "websocket" },
                .{ .name = "sec-websocket-version", .value = "13" },
                .{ .name = "sec-websocket-key", .value = &key },
            },
        });
        self.has_request = true;
        const conn = self.request.connection.?;
        {
            s.lock();
            defer s.unlock();
            self.stream = conn.stream_reader.stream;
            if (self.broken) return error.Aborted;
        }
        try self.request.sendBodiless();
        const response = try self.request.receiveHead(&.{});
        const status = @backingInt(response.head.status);
        if (status != 101) {
            if (status >= 400 and status < 500 and status != 408 and status != 429) return error.Rejected;
            return error.HandshakeFailed;
        }
        var accepted = false;
        var headers = response.head.iterateHeaders();
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept"))
                accepted = std.mem.eql(u8, h.value, &ws.acceptFor(&key));
        }
        if (!accepted) return error.HandshakeFailed;

        {
            s.lock();
            defer s.unlock();
            s.stats.connects += 1;
            // Anything sent but unconfirmed on the previous link is replayed.
            const unconfirmed = s.sent > s.journal.base;
            if (!s.options.replay) {
                s.stats.lost_bytes += s.journal.head - s.journal.base;
                s.journal.trim(s.journal.head);
            }
            s.sent = s.journal.base;
            s.replaying = s.stats.connects > 1 and s.options.realign and (unconfirmed or !s.options.replay);
            s.progress_ms = s.nowMs();
            self.open = true;
            s.cond.broadcast(io);
        }

        var messages = ws.MessageReader{ .in = conn.reader(), .allocator = s.allocator };
        defer messages.deinit();
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        while (true) {
            const m = try messages.next();
            switch (m.opcode) {
                .text => {
                    _ = arena.reset(.{ .retain_with_limit = 64 * 1024 });
                    try self.onMessage(arena.allocator(), m.data);
                },
                .ping => {
                    s.lock();
                    defer s.unlock();
                    @memcpy(self.pong[0..m.data.len], m.data);
                    self.pong_len = m.data.len;
                    s.cond.broadcast(io);
                },
                .close => {
                    const code: u16 = if (m.data.len >= 2) std.mem.readInt(u16, m.data[0..2], .big) else 1005;
                    s.lock();
                    defer s.unlock();
                    if (code == 1000) self.clean_close = true;
                    if (code >= 4400 and code < 4500) self.rejected = true;
                    return;
                },
                else => {},
            }
        }
    }

    const Envelope = struct { type: []const u8, acknowledged: bool = true, data: ?std.json.Value = null };
    const AckData = struct { byte_range: [2]u64 };
    const TranscriptData = struct {
        id: []const u8,
        is_final: bool,
        utterance: struct { text: []const u8, start: f64, end: f64 },
    };

    fn onMessage(self: *Link, arena: std.mem.Allocator, text: []const u8) !void {
        const s = self.session;
        const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const envelope = try std.json.parseFromSliceLeaky(Envelope, arena, text, lax);
        if (std.mem.eql(u8, envelope.type, "transcript")) {
            const data = try std.json.parseFromValueLeaky(TranscriptData, arena, envelope.data orelse return, lax);
            s.options.on_caption(s.options.ctx, .{
                .id = data.id,
                .text = data.utterance.text,
                .start = data.utterance.start,
                .end = data.utterance.end,
                .is_final = data.is_final,
            });
        } else if (std.mem.eql(u8, envelope.type, "audio_chunk")) {
            // A refused chunk is replayed by reconnecting from the last ack.
            if (!envelope.acknowledged) return error.ChunkRefused;
            const ack = try std.json.parseFromValueLeaky(AckData, arena, envelope.data orelse return error.ChunkRefused, lax);
            s.lock();
            defer s.unlock();
            if (self.broken) return;
            if (s.replaying) {
                try s.timeline.onReplayAck(s.allocator, s.journal.base, ack.byte_range[0]);
                s.replaying = false;
            }
            s.journal.trim(@min(s.timeline.captureOffset(ack.byte_range[1]), s.sent));
            s.progress_ms = s.nowMs();
            s.cond.broadcast(s.io);
        }
    }

    fn runWriter(self: *Link) void {
        const s = self.session;
        self.write() catch {};
        s.lock();
        defer s.unlock();
        self.breakLocked();
    }

    fn write(self: *Link) !void {
        const s = self.session;
        var buf: [8192]u8 = undefined;
        while (true) {
            var opcode: ws.Opcode = .binary;
            var payload: []const u8 = undefined;
            {
                s.lock();
                defer s.unlock();
                while (true) {
                    if (self.broken) return;
                    if (self.open) {
                        if (self.pong_len) |n| {
                            @memcpy(buf[0..n], self.pong[0..n]);
                            payload = buf[0..n];
                            opcode = .pong;
                            self.pong_len = null;
                            break;
                        }
                        const in_flight: usize = @intCast(s.sent - s.journal.base);
                        const room = s.options.window_bytes -| in_flight;
                        const chunk = s.journal.read(s.sent, buf[0..@min(room, buf.len)]);
                        if (chunk.len > 0) {
                            if (in_flight == 0) s.progress_ms = s.nowMs();
                            s.sent += chunk.len;
                            payload = chunk;
                            break;
                        }
                        if (s.stopping and s.journal.len() == 0 and !self.stop_written) {
                            self.stop_written = true;
                            s.stop_sent = true;
                            payload = "{\"type\":\"stop_recording\"}";
                            opcode = .text;
                            break;
                        }
                    }
                    s.cond.waitUncancelable(s.io, &s.mutex);
                }
            }
            var mask: [4]u8 = undefined;
            s.io.random(&mask);
            const conn = self.request.connection.?;
            try ws.writeFrame(conn.writer(), opcode, payload, mask);
            try conn.flush();
        }
    }
};
