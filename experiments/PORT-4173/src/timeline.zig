const std = @import("std");

/// A word on some audio clock, in seconds.
pub const Word = struct { word: []const u8, start: f64, end: f64 };

/// Maps the server's session clock back onto the capture clock.
///
/// Audio frames carry no offset, so when the server consumed audio but the
/// link died before the acknowledgement arrived, the replay is heard twice and
/// every later server offset is shifted. The byte range of the first
/// acknowledgement after a reconnect reveals the size of that overlap.
///
/// Two cases stay ambiguous because the protocol says nothing more: a word in
/// which both the replay start and the server's position fall, and a second
/// disconnect before the first replayed frame is acknowledged.
pub const Timeline = struct {
    /// From server offset `at` onwards, server_offset = capture_offset + shift.
    const Cut = struct { at: u64, shift: i64 };

    cuts: std.ArrayList(Cut) = .empty,
    shift: i64 = 0,
    duplicated: u64 = 0,
    lost: u64 = 0,

    pub fn deinit(self: *Timeline, allocator: std.mem.Allocator) void {
        self.cuts.deinit(allocator);
    }

    /// `base` is the capture offset the replay started from, `start` the server
    /// offset at which the server says it received that first frame.
    pub fn onReplayAck(self: *Timeline, allocator: std.mem.Allocator, base: u64, start: u64) !void {
        const shift = @as(i64, @intCast(start)) - @as(i64, @intCast(base));
        const moved = shift - self.shift;
        if (moved == 0) return;
        try self.cuts.append(allocator, .{ .at = start, .shift = shift });
        self.shift = shift;
        // Backwards means the server forgot audio it had acknowledged.
        if (moved > 0) self.duplicated += @intCast(moved) else self.lost += @intCast(-moved);
    }

    /// Capture offset for the end of the newest acknowledgement.
    pub fn captureOffset(self: *const Timeline, server_end: u64) u64 {
        return @intCast(@max(0, @as(i64, @intCast(server_end)) - self.shift));
    }

    fn captureSeconds(self: *const Timeline, server_seconds: f64, bytes_per_second: f64) f64 {
        var shift: i64 = 0;
        for (self.cuts.items) |c| {
            // A word ending exactly at a cut belongs to the audio before it.
            if (server_seconds * bytes_per_second <= @as(f64, @floatFromInt(c.at))) break;
            shift = c.shift;
        }
        return server_seconds - @as(f64, @floatFromInt(shift)) / bytes_per_second;
    }

    /// Rebuild the transcript with each stretch of captured audio transcribed
    /// once. Where two words cover the same captured audio the longer one wins,
    /// because the other was cut off by the disconnect. Returns null when
    /// nothing was replayed twice; the server text is then already right.
    /// The result is owned by the caller; word slices are borrowed.
    pub fn dedupe(self: *const Timeline, allocator: std.mem.Allocator, words: []const Word, bytes_per_second: f64) !?[]Word {
        if (self.duplicated == 0) return null;
        const sorted = try allocator.alloc(Word, words.len);
        defer allocator.free(sorted);
        for (words, sorted) |w, *out| out.* = .{
            .word = w.word,
            // Nudge the start inwards: a word starting at a cut is after it.
            .start = self.captureSeconds(w.start + 1e-6, bytes_per_second) - 1e-6,
            .end = self.captureSeconds(w.end, bytes_per_second),
        };
        std.mem.sort(Word, sorted, {}, struct {
            fn earlier(_: void, x: Word, y: Word) bool {
                return x.start < y.start;
            }
        }.earlier);

        var kept: std.ArrayList(Word) = .empty;
        errdefer kept.deinit(allocator);
        const slack = 0.02;
        next: for (sorted) |w| {
            while (kept.getLastOrNull()) |last| {
                if (last.end <= w.start + slack) break;
                if (last.end - last.start >= w.end - w.start) continue :next;
                _ = kept.pop();
            }
            try kept.append(allocator, w);
        }
        return try kept.toOwnedSlice(allocator);
    }
};
