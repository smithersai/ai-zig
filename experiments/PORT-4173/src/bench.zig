//! One measured run against a loopback server; prints a single JSON line.
//! usage: gladia-live-bench <original|batch|chunked|live> <base_url>
//!        [--seconds N] [--speed X] [--no-replay] [--no-realign] [--journal-ms N] [--chunk-ms N]
//!        [--ca FILE] [--print]
const std = @import("std");
const gladia = @import("gladia");
const provider_utils = @import("provider-utils");
const live = @import("live.zig");
const batch = @import("batch.zig");

const rate = 16_000;
const word_samples = rate * 300 / 1000;
const slot_samples = rate * 500 / 1000;
const tick_ms = 20;
const tick_bytes = rate * 2 * tick_ms / 1000;

/// Synthetic speech: word k is 300 ms of the constant sample 1000+k followed
/// by 200 ms of silence, so the mock recognizer can detect any missing,
/// repeated or reordered audio.
fn synth(offset_bytes: usize, out: []u8) void {
    for (0..out.len / 2) |i| {
        const n = offset_bytes / 2 + i;
        const v: i16 = if (n % slot_samples < word_samples) @intCast(1000 + n / slot_samples) else 0;
        std.mem.writeInt(i16, out[i * 2 ..][0..2], v, .little);
    }
}

const Recorder = struct {
    io: std.Io,
    print: bool,
    speed: f64,
    start_ns: i96 = 0,
    first_ms: ?f64 = null,
    /// Latency from the end of the spoken word to its first final caption.
    latency: []f64,
    seen: []bool,
    garbled: u32 = 0,
    repeated: u32 = 0,

    fn elapsedMs(self: *Recorder) f64 {
        const ns = std.Io.Clock.awake.now(self.io).nanoseconds - self.start_ns;
        return @as(f64, @floatFromInt(ns)) / 1e6;
    }

    fn onCaption(ptr: ?*anyopaque, c: live.Caption) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr.?));
        const now = self.elapsedMs();
        if (self.first_ms == null) self.first_ms = now;
        if (self.print) std.debug.print("{d:>8.0} ms {s} {s}\n", .{ now, if (c.is_final) "final  " else "partial", c.text });
        if (c.is_final) self.words(c.text, now);
    }

    fn words(self: *Recorder, text: []const u8, now: f64) void {
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |w| {
            const k = std.fmt.parseInt(usize, w[1..], 10) catch self.seen.len;
            if (w[0] != 'w' or k >= self.seen.len) {
                self.garbled += 1;
            } else if (self.seen[k]) {
                self.repeated += 1;
            } else {
                self.seen[k] = true;
                const spoken = @as(f64, @floatFromInt((k * slot_samples + word_samples) * 1000 / rate));
                self.latency[k] = now - if (self.speed > 0) spoken / self.speed else 0;
            }
        }
    }
};

const Score = struct { correct: u32 = 0, garbled: u32 = 0, repeated: u32 = 0, exact: bool = false };

/// Compare a transcript with the known words, in order.
fn score(arena: std.mem.Allocator, text: []const u8, total: usize) !Score {
    var s = Score{};
    const seen = try arena.alloc(bool, total);
    @memset(seen, false);
    var in_order = true;
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |w| : (count += 1) {
        const k = std.fmt.parseInt(usize, w[1..], 10) catch total;
        if (w[0] != 'w' or k >= total) {
            s.garbled += 1;
        } else if (seen[k]) {
            s.repeated += 1;
        } else {
            seen[k] = true;
            s.correct += 1;
        }
        if (k != count) in_order = false;
    }
    s.exact = in_order and count == total;
    return s;
}

/// VmHWM rather than ru_maxrss, which survives exec from a larger parent.
fn peakRssKb(arena: std.mem.Allocator, io: std.Io) !u64 {
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/self/status", .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const status = try reader.interface.allocRemaining(arena, .limited(1 << 16));
    const at = std.mem.find(u8, status, "VmHWM:") orelse return error.NoVmHWM;
    var it = std.mem.tokenizeAny(u8, status[at + 6 ..], " \t\n");
    return std.fmt.parseInt(u64, it.next() orelse return error.NoVmHWM, 10);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    const mode = args[1];
    const base_url = args[2];
    var seconds: usize = 30;
    var speed: f64 = 1;
    var replay = true;
    var realign = true;
    var print = false;
    var ca: ?[]const u8 = null;
    var journal_ms: usize = 60_000;
    var chunk_ms: usize = 5_000;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--no-replay")) {
            replay = false;
        } else if (std.mem.eql(u8, a, "--no-realign")) {
            realign = false;
        } else if (std.mem.eql(u8, a, "--print")) {
            print = true;
        } else {
            i += 1;
            if (i >= args.len) return error.Usage;
            if (std.mem.eql(u8, a, "--seconds")) {
                seconds = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, a, "--speed")) {
                speed = try std.fmt.parseFloat(f64, args[i]); // 0 = unpaced
            } else if (std.mem.eql(u8, a, "--journal-ms")) {
                journal_ms = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, a, "--chunk-ms")) {
                chunk_ms = try std.fmt.parseInt(usize, args[i], 10); // multiple of 20
            } else if (std.mem.eql(u8, a, "--ca")) {
                ca = args[i];
            } else return error.Usage;
        }
    }

    const total_words = seconds * rate / slot_samples;
    var rec = Recorder{
        .io = io,
        .print = print,
        .speed = speed,
        .latency = try arena.alloc(f64, total_words),
        .seen = try arena.alloc(bool, total_words),
    };
    @memset(rec.seen, false);
    var std_client = provider_utils.http.std_client.StdHttpClient.initWithIo(gpa, io);
    const client = std_client.asInterface();
    rec.start_ns = std.Io.Clock.awake.now(io).nanoseconds;

    const total_bytes = seconds * rate * 2;
    var tick: [tick_bytes]u8 = undefined;
    var final_text: []const u8 = "";
    var failure: []const u8 = "";
    var refused_bytes: u64 = 0;
    var stats = live.Stats{};
    var capture_ms: f64 = 0;

    if (std.mem.eql(u8, mode, "original")) {
        var provider = gladia.createGladiaWithSettings(gpa, .{ .base_url = base_url, .api_key = "synthetic", .http_client = client });
        switch (provider.asProvider().transcriptionModel("enhanced")) {
            .success => final_text = "",
            .failure => |err| failure = @errorName(err),
            .no_such_model, .not_supported => failure = "not supported",
        }
    } else if (std.mem.eql(u8, mode, "live")) {
        var session = try live.LiveSession.init(gpa, io, .{
            .base_url = base_url,
            .api_key = "synthetic",
            .sample_rate = rate,
            .on_caption = Recorder.onCaption,
            .ctx = &rec,
            .journal_bytes = journal_ms * rate * 2 / 1000,
            .stall_ms = 1_000,
            .replay = replay,
            .realign = realign,
            .ca_file = ca,
        });
        defer session.deinit();
        try session.start(client);
        rec.start_ns = std.Io.Clock.awake.now(io).nanoseconds;
        var sent: usize = 0;
        capture: while (sent < total_bytes) : (sent += tick_bytes) {
            try pace(io, rec.start_ns, sent + tick_bytes, speed);
            synth(sent, &tick);
            while (true) {
                session.pushAudio(&tick) catch |err| switch (err) {
                    error.JournalFull => {
                        // A microphone cannot wait; a file reader can.
                        if (speed > 0) {
                            refused_bytes += tick_bytes;
                            break;
                        }
                        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
                        continue;
                    },
                    else => {
                        failure = @errorName(err);
                        break :capture;
                    },
                };
                break;
            }
        }
        capture_ms = rec.elapsedMs();
        if (session.finish(client)) |t| {
            final_text = try arena.dupe(u8, t.text);
        } else |err| failure = @errorName(err);
        stats = session.getStats();
    } else if (std.mem.eql(u8, mode, "batch") or std.mem.eql(u8, mode, "chunked")) {
        const pcm = try gpa.alloc(u8, total_bytes);
        defer gpa.free(pcm);
        const step = if (mode[0] == 'b') total_bytes else chunk_ms / tick_ms * tick_bytes;
        const options = batch.Options{ .base_url = base_url, .api_key = "synthetic", .sample_rate = rate };
        var joined: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        while (at < total_bytes) {
            const end = @min(at + step, total_bytes);
            while (at < end) : (at += tick_bytes) {
                if (speed > 0) try pace(io, rec.start_ns, at + tick_bytes, speed);
                synth(at, pcm[at..][0..tick_bytes]);
            }
            capture_ms = rec.elapsedMs();
            var request_arena = std.heap.ArenaAllocator.init(gpa);
            defer request_arena.deinit();
            const from = (end - 1) / step * step;
            const t = batch.transcribePcm(client, request_arena.allocator(), io, options, pcm[from..end]) catch |err| {
                failure = @errorName(err);
                continue;
            };
            if (t.text.len == 0) continue;
            Recorder.onCaption(&rec, .{ .id = "batch", .text = t.text, .start = 0, .end = 0, .is_final = true });
            try joined.appendSlice(arena, t.text);
            try joined.append(arena, ' ');
        }
        final_text = joined.items;
    } else return error.Usage;

    const total_ms = rec.elapsedMs();
    const result = try score(arena, final_text, total_words);
    var n: usize = 0;
    for (rec.seen, rec.latency) |seen, l| if (seen) {
        rec.latency[n] = l;
        n += 1;
    };
    const lat = rec.latency[0..n];
    std.mem.sort(f64, lat, {}, std.sort.asc(f64));
    const line = try std.json.Stringify.valueAlloc(arena, .{
        .mode = mode,
        .audio_s = seconds,
        .words = total_words,
        .err = failure,
        .first_caption_ms = rec.first_ms,
        .p50_ms = if (n > 0) @as(?f64, lat[n / 2]) else null,
        .p95_ms = if (n > 0) @as(?f64, lat[@min(n - 1, n * 95 / 100)]) else null,
        .max_ms = if (n > 0) @as(?f64, lat[n - 1]) else null,
        .live_correct = n,
        .live_garbled = rec.garbled,
        .live_repeated = rec.repeated,
        .final_correct = result.correct,
        .final_garbled = result.garbled,
        .final_repeated = result.repeated,
        .final_exact = result.exact,
        .refused_bytes = refused_bytes,
        .stats = stats,
        .capture_ms = capture_ms,
        .total_ms = total_ms,
        .peak_rss_kb = try peakRssKb(arena, io),
    }, .{});
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    try out.interface.writeAll(line);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

/// Sleep until the capture clock has produced `bytes` of audio.
fn pace(io: std.Io, start_ns: i96, bytes: usize, speed: f64) !void {
    if (speed <= 0) return;
    const due = @as(f64, @floatFromInt(bytes)) / (rate * 2) / speed * 1e9;
    const target = std.Io.Timestamp.fromNanoseconds(start_ns + @as(i96, @intFromFloat(due)));
    try target.withClock(.awake).wait(io);
}
