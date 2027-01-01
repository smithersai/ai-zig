const std = @import("std");
const testing = std.testing;
const Journal = @import("journal.zig").Journal;
const Timeline = @import("timeline.zig").Timeline;
const Word = @import("timeline.zig").Word;
const ws = @import("ws.zig");

test {
    testing.refAllDecls(@import("live.zig"));
    testing.refAllDecls(@import("batch.zig"));
}

test "journal replays unacknowledged bytes across the wrap point" {
    var j = try Journal.init(testing.allocator, 8);
    defer j.deinit(testing.allocator);
    try j.push("abcdef");
    j.trim(4);
    try j.push("ghijkl");
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("efghijkl", j.read(4, &out));
    try testing.expectEqualStrings("jkl", j.read(9, &out));
    try testing.expectEqualStrings("ef", j.read(4, out[0..2]));
}

test "journal refuses overflow without storing part of it" {
    var j = try Journal.init(testing.allocator, 4);
    defer j.deinit(testing.allocator);
    try j.push("abc");
    try testing.expectError(error.JournalFull, j.push("de"));
    try testing.expectEqual(3, j.head);
    try j.push("d");
    j.trim(99);
    try testing.expectEqual(0, j.len());
}

test "journal matches a reference model under random operations" {
    var prng = std.Random.DefaultPrng.init(4173);
    const r = prng.random();
    var j = try Journal.init(testing.allocator, 97);
    defer j.deinit(testing.allocator);
    for (0..20_000) |_| {
        if (r.boolean()) {
            var in: [40]u8 = undefined;
            const n = r.uintAtMost(usize, in.len);
            for (in[0..n], 0..) |*b, k| b.* = @truncate((j.head + k) *% 31);
            const fits = n <= 97 - j.len();
            if (j.push(in[0..n])) |_| try testing.expect(fits) else |_| try testing.expect(!fits);
        } else {
            j.trim(j.base + r.uintAtMost(u64, 50));
        }
        var out: [97]u8 = undefined;
        const from = j.base + r.uintAtMost(u64, j.len());
        const got = j.read(from, &out);
        try testing.expectEqual(j.head - from, got.len);
        for (got, 0..) |b, k| try testing.expectEqual(@as(u8, @truncate((from + k) *% 31)), b);
    }
}

test "timeline: a clean resume changes nothing" {
    var t = Timeline{};
    defer t.deinit(testing.allocator);
    try t.onReplayAck(testing.allocator, 1000, 1000);
    try testing.expectEqual(0, t.duplicated);
    try testing.expectEqual(2000, t.captureOffset(2000));
    try testing.expectEqual(null, try t.dedupe(testing.allocator, &.{}, 1));
}

test "timeline: overlaps after several lost acknowledgements accumulate" {
    var t = Timeline{};
    defer t.deinit(testing.allocator);
    try t.onReplayAck(testing.allocator, 1000, 9000);
    try testing.expectEqual(8000, t.duplicated);
    try testing.expectEqual(1500, t.captureOffset(9500));
    try t.onReplayAck(testing.allocator, 2000, 10_300);
    try testing.expectEqual(8300, t.duplicated);
    try testing.expectEqual(2000, t.captureOffset(10_300));
}

test "timeline: audio the server forgot is counted as lost" {
    var t = Timeline{};
    defer t.deinit(testing.allocator);
    try t.onReplayAck(testing.allocator, 5000, 4000);
    try testing.expectEqual(1000, t.lost);
    try testing.expectEqual(6000, t.captureOffset(5000));
}

test "timeline: each captured word is kept once, whichever copy is whole" {
    // 100 bytes per second. The server heard 0..10 s, then a replay from 7 s.
    var t = Timeline{};
    defer t.deinit(testing.allocator);
    try t.onReplayAck(testing.allocator, 700, 1000);
    const heard = [_]Word{
        .{ .word = "one", .start = 5, .end = 6 },
        .{ .word = "two", .start = 6.5, .end = 7.5 }, // whole; replay has its tail
        .{ .word = "three", .start = 8, .end = 9 }, // whole in both
        .{ .word = "fo", .start = 9.5, .end = 10 }, // cut by the disconnect
        .{ .word = "o", .start = 10, .end = 10.5 },
        .{ .word = "three", .start = 11, .end = 12 },
        .{ .word = "four", .start = 12.5, .end = 13.5 },
        .{ .word = "five", .start = 14, .end = 15 },
    };
    const got = (try t.dedupe(testing.allocator, &heard, 100)).?;
    defer testing.allocator.free(got);
    const want = [_][]const u8{ "one", "two", "three", "four", "five" };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g.word);
    try testing.expectApproxEqAbs(@as(f64, 9.5), got[3].start, 1e-3);
    try testing.expectApproxEqAbs(@as(f64, 12), got[4].end, 1e-3);
}

test "client frames use every RFC 6455 length form and unmask correctly" {
    var payload: [70_000]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 7);
    const mask = [4]u8{ 1, 2, 3, 4 };
    for ([_]usize{ 0, 125, 126, 65_535, 65_536, 70_000 }) |n| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try ws.writeFrame(&out.writer, .binary, payload[0..n], mask);
        const f = out.written();
        const header: usize = if (n < 126) 2 else if (n < 65_536) 4 else 10;
        try testing.expectEqual(0x82, f[0]);
        try testing.expectEqual(header + 4 + n, f.len);
        try testing.expect(f[1] & 0x80 != 0);
        for (f[header + 4 ..], payload[0..n], 0..) |got, want, i| try testing.expectEqual(want, got ^ mask[i & 3]);
    }
}

fn expectRead(bytes: []const u8, want: ws.ReadError) !void {
    var in = std.Io.Reader.fixed(bytes);
    var r = ws.MessageReader{ .in = &in, .allocator = testing.allocator, .max_size = 16 };
    defer r.deinit();
    try testing.expectError(want, r.next());
}

test "server messages: fragments reassemble around a ping" {
    var in = std.Io.Reader.fixed("\x01\x02he" ++ "\x89\x01!" ++ "\x80\x03llo" ++ "\x81\x02ok" ++ "\x88\x02\x03\xe8");
    var r = ws.MessageReader{ .in = &in, .allocator = testing.allocator };
    defer r.deinit();
    const ping = try r.next();
    try testing.expectEqual(.ping, ping.opcode);
    try testing.expectEqualStrings("!", ping.data);
    try testing.expectEqualStrings("hello", (try r.next()).data);
    try testing.expectEqualStrings("ok", (try r.next()).data);
    try testing.expectEqual(.close, (try r.next()).opcode);
    try testing.expectError(error.EndOfStream, r.next());
}

test "server messages: malformed input is refused" {
    try expectRead("\x81\x82abcd12", error.ProtocolError); // masked by server
    try expectRead("\xc1\x01a", error.ProtocolError); // reserved bit
    try expectRead("\x80\x01a", error.ProtocolError); // stray continuation
    try expectRead("\x09\x00", error.ProtocolError); // fragmented ping
    try expectRead("\x83\x00", error.ProtocolError); // unknown opcode
    try expectRead("\x81\x7f\xff\xff\xff\xff\xff\xff\xff\xff", error.MessageTooLarge);
    try expectRead("\x81\x05ab", error.EndOfStream); // cut mid-message
}

test "handshake accept key matches the RFC 6455 example" {
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &ws.acceptFor("dGhlIHNhbXBsZSBub25jZQ=="));
}
