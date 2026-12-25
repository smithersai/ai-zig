//! Plays a raw linear16 file at real-time speed into one transcription design and
//! prints one JSON line per event: {"t":<seconds since first audio>,"kind":...}.
//!
//!   original  the shipped provider, through its public interface
//!   batch     shipped query builder + StdHttpClient, one POST when speech ends
//!   rolling   the same HTTP stack, POSTing unconfirmed audio every --interval ms
//!   live      live.zig
//!   naive     live.zig without replay (ablation)

const std = @import("std");
const Io = std.Io;
const deepgram = @import("deepgram");
const provider_utils = @import("provider-utils");
const live = @import("live.zig");

const rate = 16000;
const bytes_per_second = 2 * rate;
const step_ms = 20;
const step_bytes = bytes_per_second * step_ms / 1000;

const Args = struct {
    variant: []const u8 = "live",
    base: []const u8 = "http://127.0.0.1:8080",
    audio: []const u8 = "",
    key: []const u8 = "test-key",
    ca: ?[]const u8 = null,
    interval: u32 = 1000,
    /// Stop delivering audio for `mute_ms` once `mute_at_ms` of audio was sent.
    mute_at_ms: u32 = 0,
    mute_ms: u32 = 0,
    buffer_s: f64 = 120,
    give_up_ms: u32 = 60000,
    human: bool = false,
};

const Log = struct {
    io: Io,
    out: *Io.Writer,
    human: bool,
    mutex: Io.Mutex = .init,
    start_ns: i96 = 0,

    fn emit(l: *Log, kind: []const u8, words: []const live.Word, note: []const u8) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        const t = @as(f64, @floatFromInt(Io.Clock.awake.now(l.io).nanoseconds - l.start_ns)) / 1e9;
        l.write(t, kind, words, note) catch std.process.exit(1);
    }

    fn write(l: *Log, t: f64, kind: []const u8, words: []const live.Word, note: []const u8) !void {
        if (l.human) {
            try l.out.print("{d:7.2}s {s:<12} {s}", .{ t, kind, note });
            for (words) |w| try l.out.print(" {s}", .{w.text});
            try l.out.writeByte('\n');
        } else {
            try std.json.Stringify.value(.{ .t = t, .kind = kind, .note = note, .words = words }, .{}, l.out);
            try l.out.writeByte('\n');
        }
        try l.out.flush();
    }
};

fn onEvent(ctx: ?*anyopaque, event: live.Event) void {
    const l: *Log = @ptrCast(@alignCast(ctx.?));
    var buf: [128]u8 = undefined;
    switch (event) {
        .interim => |w| l.emit("interim", w, ""),
        .final => |w| l.emit("final", w, ""),
        .connected => |c| l.emit("connected", &.{}, std.fmt.bufPrint(&buf, "replaying {d:.2}s", .{c.replay_seconds}) catch ""),
        .disconnected => |why| l.emit("disconnected", &.{}, why),
        .gap => |g| l.emit("gap", &.{}, std.fmt.bufPrint(&buf, "{d:.2}-{d:.2}", .{ g.start, g.end }) catch ""),
        .failed => |why| l.emit("failed", &.{}, why),
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try parseArgs(init);
    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    var log: Log = .{ .io = io, .out = &stdout.interface, .human = args.human };
    log.start_ns = Io.Clock.awake.now(io).nanoseconds;

    if (std.mem.eql(u8, args.variant, "original")) return original(gpa, &log);

    const pcm = try Io.Dir.cwd().readFileAlloc(io, args.audio, gpa, .unlimited);
    defer gpa.free(pcm);
    if (std.mem.eql(u8, args.variant, "live") or std.mem.eql(u8, args.variant, "naive"))
        return runLive(gpa, io, args, pcm, &log, std.mem.eql(u8, args.variant, "live"));
    var http: Http = .{ .gpa = gpa, .io = io, .args = args, .client = .initWithIo(gpa, io) };
    if (std.mem.eql(u8, args.variant, "batch")) return batch(gpa, io, args, pcm, &http, &log);
    if (std.mem.eql(u8, args.variant, "rolling")) return rolling(gpa, io, args, pcm, &http, &log);
    return error.UnknownVariant;
}

fn parseArgs(init: std.process.Init) !Args {
    var args: Args = .{};
    var it = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = it.skip();
    outer: while (it.next()) |flag| {
        if (std.mem.eql(u8, flag, "--human")) {
            args.human = true;
            continue;
        }
        const value = it.next() orelse return error.MissingValue;
        inline for (@typeInfo(Args).@"struct".field_names) |name| {
            const T = @FieldType(Args, name);
            if (T == bool) continue;
            if (flag.len > 2 and std.mem.eql(u8, flag[2..], name)) {
                @field(args, name) = switch (T) {
                    u32 => try std.fmt.parseInt(u32, value, 10),
                    f64 => try std.fmt.parseFloat(f64, value),
                    else => value,
                };
                continue :outer;
            }
        }
        return error.UnknownFlag;
    }
    return args;
}

fn original(gpa: std.mem.Allocator, log: *Log) !void {
    var provider = deepgram.createDeepgramWithSettings(gpa, .{ .api_key = "test-key" });
    defer provider.deinit();
    const p = provider.asProvider();
    const lookup = p.vtable.transcriptionModel orelse return log.emit("failed", &.{}, "no transcription entry point");
    switch (lookup(p.impl, "nova-2")) {
        .success => log.emit("model", &.{}, "available"),
        .failure => |err| log.emit("failed", &.{}, @errorName(err)),
        else => |other| log.emit("failed", &.{}, @tagName(other)),
    }
}

/// Paces audio on absolute deadlines so that slow consumers do not stretch it.
const Player = struct {
    io: Io,
    args: Args,
    pcm: []const u8,
    offset: usize = 0,
    due_ns: i96,

    fn next(p: *Player) ?[]const u8 {
        if (p.offset == p.pcm.len) return null;
        const n = @min(step_bytes, p.pcm.len - p.offset);
        // A chunk exists only after its last sample was spoken.
        p.due_ns += step_ms * std.time.ns_per_ms;
        if (p.args.mute_ms > 0 and p.offset == p.args.mute_at_ms * (bytes_per_second / 1000))
            p.due_ns += @as(i96, p.args.mute_ms) * std.time.ns_per_ms;
        sleepUntil(p.io, p.due_ns);
        defer p.offset += n;
        return p.pcm[p.offset..][0..n];
    }
};

fn sleepUntil(io: Io, due_ns: i96) void {
    const now = Io.Clock.awake.now(io).nanoseconds;
    if (due_ns > now) io.sleep(.{ .nanoseconds = due_ns - now }, .awake) catch {};
}

fn runLive(gpa: std.mem.Allocator, io: Io, args: Args, pcm: []const u8, log: *Log, replay: bool) !void {
    const url = try std.fmt.allocPrint(gpa, "{s}/v1/listen", .{args.base});
    defer gpa.free(url);
    const session = try live.Session.open(gpa, io, .{
        .url = url,
        .api_key = args.key,
        .params = &.{.{ .key = "keywords", .value = "R&D budget:2" }},
        .on_event = onEvent,
        .ctx = log,
        .ca_file = args.ca,
        .replay = replay,
        .max_buffer_seconds = args.buffer_s,
        .give_up_ms = args.give_up_ms,
    });
    defer session.deinit();
    var player: Player = .{ .io = io, .args = args, .pcm = pcm, .due_ns = log.start_ns };
    var worst_ns: i96 = 0;
    while (player.next()) |chunk| {
        const before = Io.Clock.awake.now(io).nanoseconds;
        session.sendAudio(chunk) catch break;
        worst_ns = @max(worst_ns, Io.Clock.awake.now(io).nanoseconds - before);
    }
    const r = session.finish();
    var buf: [256]u8 = undefined;
    log.emit("result", r.words, try std.fmt.bufPrint(&buf, "complete={} unconfirmed={d:.2} gap={d:.2} reconnects={d} worst_send_ms={d:.2} failure={s}", .{
        r.complete,                              r.unconfirmed_seconds,   r.gap_seconds, r.reconnects,
        @as(f64, @floatFromInt(worst_ns)) / 1e6, r.failure orelse "none",
    }));
}

/// One POST /v1/listen through the repository's own HTTP client and query builder.
const Http = struct {
    gpa: std.mem.Allocator,
    io: Io,
    args: Args,
    client: provider_utils.http.std_client.StdHttpClient,

    const Reply = struct { arena: *std.heap.ArenaAllocator, body: ?[]const u8 = null, status: u16 = 0 };

    fn onResponse(ctx: ?*anyopaque, r: provider_utils.HttpClient.Response) void {
        const reply: *Reply = @ptrCast(@alignCast(ctx.?));
        reply.status = r.status_code;
        reply.body = reply.arena.allocator().dupe(u8, r.body) catch null;
    }

    fn onError(_: ?*anyopaque, _: provider_utils.HttpClient.HttpError) void {}

    fn post(h: *Http, url: []const u8, audio: []const u8, reply: *Reply, finished: *Io.Event) void {
        defer finished.set(h.io);
        h.client.asInterface().request(.{ .method = .POST, .url = url, .body = audio, .headers = &.{
            .{ .name = "Authorization", .value = "Token test-key" },
            .{ .name = "Content-Type", .value = "audio/raw" },
        } }, reply.arena.allocator(), onResponse, onError, reply);
    }

    /// `StdHttpClient` ignores `timeout_ms`, so the timeout is applied here.
    fn transcribe(h: *Http, arena: *std.heap.ArenaAllocator, audio: []const u8, timeout_ms: u32) ![]live.Word {
        const a = arena.allocator();
        const model = deepgram.DeepgramTranscriptionModel.init(a, "nova-2", h.args.base, .{});
        const query = try model.buildQueryParams(.{ .punctuate = false });
        const url = try std.fmt.allocPrint(a, "{s}/v1/listen?{s}&encoding=linear16&sample_rate={d}", .{ h.args.base, query, rate });
        var reply: Reply = .{ .arena = arena };
        var finished: Io.Event = .unset;
        var task = try h.io.concurrent(post, .{ h, url, audio, &reply, &finished });
        finished.waitTimeout(h.io, live.after(timeout_ms)) catch {};
        task.cancel(h.io);
        if (reply.status != 200) return error.RequestFailed;
        const parsed = try std.json.parseFromSliceLeaky(struct {
            results: struct { channels: []const struct { alternatives: []const struct {
                words: []const struct { word: []const u8, start: f64, end: f64 },
            } } },
        }, a, reply.body orelse return error.RequestFailed, .{ .ignore_unknown_fields = true });
        const heard = parsed.results.channels[0].alternatives[0].words;
        const words = try a.alloc(live.Word, heard.len);
        for (words, heard) |*w, x| w.* = .{ .text = x.word, .start = x.start, .end = x.end };
        return words;
    }
};

fn batch(gpa: std.mem.Allocator, io: Io, args: Args, pcm: []const u8, http: *Http, log: *Log) !void {
    var player: Player = .{ .io = io, .args = args, .pcm = pcm, .due_ns = log.start_ns };
    while (player.next()) |_| {}
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..5) |attempt| {
        const words = http.transcribe(&arena, pcm, 10_000) catch |err| {
            log.emit("disconnected", &.{}, @errorName(err));
            try io.sleep(.fromMilliseconds(@as(i64, 200) << @intCast(attempt)), .awake);
            continue;
        };
        log.emit("final", words, "");
        return log.emit("result", words, "complete=true");
    }
    log.emit("result", &.{}, "complete=false");
}

const Mic = struct {
    player: Player,
    mutex: Io.Mutex = .init,
    ready: usize = 0,
    ended: bool = false,

    fn run(m: *Mic) void {
        while (m.player.next()) |chunk| {
            m.mutex.lockUncancelable(m.player.io);
            m.ready += chunk.len;
            m.mutex.unlock(m.player.io);
        }
        m.mutex.lockUncancelable(m.player.io);
        m.ended = true;
        m.mutex.unlock(m.player.io);
    }
};

fn rolling(gpa: std.mem.Allocator, io: Io, args: Args, pcm: []const u8, http: *Http, log: *Log) !void {
    // A word this close to the end of the window may still be growing.
    const hold_back = 0.3;
    var mic: Mic = .{ .player = .{ .io = io, .args = args, .pcm = pcm, .due_ns = log.start_ns } };
    var mic_task = try io.concurrent(Mic.run, .{&mic});
    defer mic_task.await(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var kept: std.heap.ArenaAllocator = .init(gpa);
    defer kept.deinit();
    var all: std.ArrayList(live.Word) = .empty;
    var commit: live.Commit = .{};
    var last_len: usize = 0;
    var tick = log.start_ns;
    while (true) {
        tick = @max(tick + @as(i96, args.interval) * std.time.ns_per_ms, Io.Clock.awake.now(io).nanoseconds);
        while (Io.Clock.awake.now(io).nanoseconds < tick) {
            mic.mutex.lockUncancelable(io);
            const ended = mic.ended;
            mic.mutex.unlock(io);
            if (ended) break;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        mic.mutex.lockUncancelable(io);
        const len = mic.ready;
        const ended = mic.ended;
        mic.mutex.unlock(io);
        if (len == last_len and !ended) continue;
        _ = arena.reset(.retain_capacity);
        const from: usize = @intCast(commit.bytes(rate));
        const words = http.transcribe(&arena, pcm[from..len], 5000) catch |err| {
            log.emit("disconnected", &.{}, @errorName(err));
            if (ended) try io.sleep(.fromMilliseconds(200), .awake);
            continue;
        };
        last_len = len;
        for (words) |*w| {
            w.start += commit.seconds;
            w.end += commit.seconds;
        }
        const window_end = @as(f64, @floatFromInt(len)) / bytes_per_second;
        const fresh = commit.fresh(words);
        var n: usize = 0;
        while (n < fresh.len and (ended or fresh[n].end < window_end - hold_back)) n += 1;
        for (fresh[0..n]) |w| {
            var copy = w;
            copy.text = try kept.allocator().dupe(u8, w.text);
            try all.append(kept.allocator(), copy);
        }
        if (n > 0) log.emit("final", fresh[0..n], "");
        if (n < fresh.len) log.emit("interim", fresh[n..], "");
        if (n > 0 or fresh.len == 0) commit.advance(fresh[0..n], window_end);
        if (ended) return log.emit("result", all.items, "complete=true");
    }
}

test {
    _ = live;
    _ = @import("websocket.zig");
}

test "shipped query builder does not encode values" {
    const model = deepgram.DeepgramTranscriptionModel.init(std.testing.allocator, "nova-2", "", .{});
    const q = try model.buildQueryParams(.{ .keywords = &.{"R&D budget:2"} });
    defer std.testing.allocator.free(q);
    try std.testing.expectEqualStrings("model=nova-2&keywords=R&D budget:2", q);
}
