//! Playback ledger: the single record of which speech reached the speaker.
//!
//! The network side appends PCM and word timestamps, the audio callback pulls
//! samples, and `interrupt` turns the play cursor back into the exact prefix of
//! the assistant's text that the listener heard. It has no transport knowledge.
const std = @import("std");
const Io = std.Io;

pub const Word = struct { text: []const u8, begin_ms: u32, end_ms: u32 };

pub const Heard = struct {
    /// Prefix of the source text that was fully spoken. Caller-owned.
    text: []const u8,
    /// False if any timestamp was missing or did not match the source text. The
    /// prefix is then a lower bound: it can omit heard words.
    exact: bool,
    played_ms: u64,
};

/// Maps spoken words onto a source text. `end` only moves past a source token
/// once all of it has been spoken, so the result never overstates.
pub const Aligner = struct {
    source: []const u8,
    end: usize = 0,
    exact: bool = true,
    /// Letters of the token after `end` that were already spoken ("well-known").
    partial: usize = 0,

    const lookahead = 6;

    pub fn feed(self: *Aligner, spoken: []const u8) void {
        if (letterCount(spoken) == 0) return;
        var pos = self.end;
        var skip = self.partial;
        for (0..lookahead) |_| {
            const token = nextToken(self.source, pos) orelse break;
            if (matchLetters(token.text, skip, spoken)) |total| {
                if (total == letterCount(token.text)) {
                    self.end = token.end;
                    self.partial = 0;
                } else {
                    self.end = token.start;
                    self.partial = total;
                }
                return;
            }
            pos = token.end;
            skip = 0;
        }
        self.exact = false;
    }

    pub fn atEnd(self: *const Aligner) bool {
        return self.partial == 0 and nextToken(self.source, self.end) == null;
    }

    const Token = struct { text: []const u8, start: usize, end: usize };

    /// Next whitespace-separated token that contains something pronounceable.
    fn nextToken(source: []const u8, from: usize) ?Token {
        var i = from;
        while (i < source.len) {
            while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
            const start = i;
            while (i < source.len and !std.ascii.isWhitespace(source[i])) i += 1;
            if (letterCount(source[start..i]) > 0) return .{ .text = source[start..i], .start = start, .end = i };
        }
        return null;
    }

    fn isLetter(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c >= 0x80;
    }

    fn letterCount(s: []const u8) usize {
        var n: usize = 0;
        for (s) |c| n += @intFromBool(isLetter(c));
        return n;
    }

    /// If `spoken` matches `token` after its first `skip` letters, returns how
    /// many letters of the token have been spoken in total.
    fn matchLetters(token: []const u8, skip: usize, spoken: []const u8) ?usize {
        var seen: usize = 0;
        var t: usize = 0;
        while (seen < skip) : (t += 1) seen += @intFromBool(isLetter(token[t]));
        for (spoken) |c| {
            if (!isLetter(c)) continue;
            while (t < token.len and !isLetter(token[t])) t += 1;
            if (t == token.len or std.ascii.toLower(token[t]) != std.ascii.toLower(c)) return null;
            t += 1;
            seen += 1;
        }
        return seen;
    }
};

const Segment = struct {
    text: []const u8,
    pcm: std.ArrayList(i16) = .empty,
    words: std.ArrayList(Word) = .empty,
    done: bool = false,
};

pub const Ledger = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    rate: u32,
    mutex: Io.Mutex = .init,
    source: std.ArrayList(u8) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    seg: usize = 0,
    off: usize = 0,
    played: u64 = 0,
    gap: u64 = 0,
    received: u64 = 0,
    spoken_words: usize = 0,
    muted: bool = false,
    complete: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: Io, rate: u32) Ledger {
        return .{ .arena = .init(gpa), .io = io, .rate = rate };
    }

    pub fn deinit(self: *Ledger) void {
        self.arena.deinit();
    }

    pub fn addSource(self: *Ledger, text: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.source.appendSlice(self.arena.allocator(), text);
    }

    /// Opens the next segment in play order. `text` is what it will speak.
    pub fn openSegment(self: *Ledger, text: []const u8) !usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const a = self.arena.allocator();
        try self.segments.append(a, .{ .text = try a.dupe(u8, text) });
        return self.segments.items.len - 1;
    }

    /// Sets the text of a segment whose first message did not carry it.
    pub fn setText(self: *Ledger, segment: usize, text: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = &self.segments.items[segment];
        if (s.text.len == 0) s.text = try self.arena.allocator().dupe(u8, text);
    }

    /// Copy of source[from..to]. Caller-owned.
    pub fn copySource(self: *Ledger, gpa: std.mem.Allocator, from: usize, to: usize) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return gpa.dupe(u8, self.source.items[@min(from, to)..to]);
    }

    /// Appends little-endian signed 16-bit mono PCM.
    pub fn appendPcm(self: *Ledger, segment: usize, bytes: []const u8) !void {
        if (bytes.len % 2 != 0) return error.OddPcmLength;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.muted) return;
        const out = try self.segments.items[segment].pcm.addManyAsSlice(self.arena.allocator(), bytes.len / 2);
        for (out, 0..) |*s, i| s.* = std.mem.readInt(i16, bytes[i * 2 ..][0..2], .little);
        self.received += out.len;
    }

    /// Word times are relative to the start of the segment.
    pub fn appendWord(self: *Ledger, segment: usize, word: Word) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const a = self.arena.allocator();
        var copy = word;
        copy.text = try a.dupe(u8, word.text);
        try self.segments.items[segment].words.append(a, copy);
        self.spoken_words += 1;
    }

    pub fn finishSegment(self: *Ledger, segment: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.segments.items[segment].done = true;
    }

    /// No more segments will be opened.
    pub fn finishInput(self: *Ledger) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.complete = true;
    }

    /// Fills `out` for the audio device, zero-padded. Returns real samples.
    pub fn pull(self: *Ledger, out: []i16) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        @memset(out, 0);
        if (self.muted) return 0;
        var n: usize = 0;
        while (n < out.len and self.seg < self.segments.items.len) {
            const s = &self.segments.items[self.seg];
            const take = @min(out.len - n, s.pcm.items.len - self.off);
            @memcpy(out[n..][0..take], s.pcm.items[self.off..][0..take]);
            self.off += take;
            n += take;
            if (self.off < s.pcm.items.len or !s.done) break;
            self.seg += 1;
            self.off = 0;
        }
        self.played += n;
        if (self.played > 0 and !self.endedLocked()) self.gap += out.len - n;
        return n;
    }

    pub fn ended(self: *Ledger) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.endedLocked();
    }

    fn endedLocked(self: *const Ledger) bool {
        return self.complete and self.seg == self.segments.items.len;
    }

    /// Audio that can play without a gap from now, in milliseconds.
    pub fn runwayMs(self: *Ledger) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var samples: u64 = 0;
        for (self.segments.items[self.seg..], 0..) |s, i| {
            samples += s.pcm.items.len - if (i == 0) self.off else 0;
            if (!s.done) break;
        }
        return samples * 1000 / self.rate;
    }

    pub fn spokenWords(self: *Ledger) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.spoken_words;
    }

    /// Silences output at once and reports what was heard. Later audio is dropped.
    pub fn interrupt(self: *Ledger, gpa: std.mem.Allocator) !Heard {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.muted = true;
        var all: Aligner = .{ .source = self.source.items };
        var exact = true;
        for (self.segments.items, 0..) |s, i| {
            if (i > self.seg) break;
            const cursor = if (i < self.seg) s.pcm.items.len else self.off;
            if (cursor == 0) continue;
            var own: Aligner = .{ .source = s.text };
            for (s.words.items) |w| {
                if (self.toSamples(w.end_ms) > cursor) break;
                all.feed(w.text);
                own.feed(w.text);
            }
            if (s.words.items.len == 0 and i < self.seg) {
                // No timestamps, but all of the segment played: its text counts.
                var it = std.mem.tokenizeAny(u8, s.text, &std.ascii.whitespace);
                while (it.next()) |t| all.feed(t);
                continue;
            }
            const last_end = if (s.words.getLastOrNull()) |w| self.toSamples(w.end_ms) else 0;
            if (cursor > last_end and (s.text.len == 0 or !own.atEnd())) exact = false;
        }
        return .{
            .text = try gpa.dupe(u8, self.source.items[0..all.end]),
            .exact = exact and all.exact,
            .played_ms = self.played * 1000 / self.rate,
        };
    }

    /// After a dropped stream: cuts the unfinished segment back to its last
    /// complete word and returns the source offset to synthesize from.
    pub fn resumeFrom(self: *Ledger) !usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.segments.items, 0..) |*s, i| {
            if (s.done) continue;
            var keep: usize = 0;
            var words: usize = 0;
            for (s.words.items) |w| {
                if (self.toSamples(w.end_ms) > s.pcm.items.len) break;
                keep = self.toSamples(w.end_ms);
                words += 1;
            }
            // Samples already played cannot be taken back.
            if (i == self.seg) keep = @max(keep, self.off);
            s.words.shrinkRetainingCapacity(words);
            s.pcm.shrinkRetainingCapacity(keep);
            // Stand-in for the pause between words that the cut removed.
            if (keep > 0) try s.pcm.appendNTimes(self.arena.allocator(), 0, self.toSamples(resume_pause_ms));
            var own: Aligner = .{ .source = s.text };
            for (s.words.items) |w| own.feed(w.text);
            s.text = s.text[0..own.end];
            s.done = true;
        }
        var all: Aligner = .{ .source = self.source.items };
        for (self.segments.items) |s| for (s.words.items) |w| all.feed(w.text);
        return all.end;
    }

    const resume_pause_ms = 40;

    fn toSamples(self: *const Ledger, ms: u32) usize {
        return @intCast(@as(u64, ms) * self.rate / 1000);
    }
};

const testing = std.testing;

fn testLedger(source: []const u8) !Ledger {
    var l = Ledger.init(testing.allocator, testing.io, 1000);
    errdefer l.deinit();
    try l.addSource(source);
    return l;
}

fn addTone(l: *Ledger, seg: usize, level: u8, count: usize) !void {
    for (0..count) |_| try l.appendPcm(seg, &.{ level, 0 });
}

/// Adds a segment of 100 ms words at 1 kHz, so one sample is one millisecond.
fn speak(l: *Ledger, text: []const u8, done: bool) !usize {
    const seg = try l.openSegment(text);
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    var t: u32 = 0;
    while (it.next()) |w| : (t += 100) {
        try addTone(l, seg, 1, 100);
        try l.appendWord(seg, .{ .text = w, .begin_ms = t, .end_ms = t + 100 });
    }
    if (done) l.finishSegment(seg);
    return seg;
}

fn expectHeard(l: *Ledger, text: []const u8, exact: bool) !void {
    const h = try l.interrupt(testing.allocator);
    defer testing.allocator.free(h.text);
    try testing.expectEqualStrings(text, h.text);
    try testing.expectEqual(exact, h.exact);
}

test "interrupt reports only fully spoken words and silences output" {
    var l = try testLedger("One two, three four.");
    defer l.deinit();
    _ = try speak(&l, "One two, three four.", true);
    var out: [299]i16 = undefined;
    try testing.expectEqual(299, l.pull(&out));
    try expectHeard(&l, "One two,", true);
    try testing.expectEqual(0, l.pull(&out));
    for (out) |s| try testing.expectEqual(0, s);
}

test "heard text spans segments and nothing heard is empty" {
    var l = try testLedger("One two. Three four.");
    defer l.deinit();
    _ = try speak(&l, "One two.", true);
    _ = try speak(&l, "Three four.", false);
    var out: [300]i16 = undefined;
    _ = l.pull(&out);
    try expectHeard(&l, "One two. Three", true);

    var empty = try testLedger("One two.");
    defer empty.deinit();
    try expectHeard(&empty, "", true);
}

test "normalized speech is a flagged lower bound that recovers" {
    var a: Aligner = .{ .source = "Save 15% on well-known brands" };
    for ([_][]const u8{ "save", "fifteen" }) |w| a.feed(w);
    try testing.expectEqualStrings("Save", a.source[0..a.end]);
    try testing.expect(!a.exact);
    for ([_][]const u8{ "percent", "on", "well" }) |w| a.feed(w);
    try testing.expectEqualStrings("Save 15% on ", a.source[0..a.end]);
    a.feed("known");
    try testing.expectEqualStrings("Save 15% on well-known", a.source[0..a.end]);
    a.feed("brands");
    try testing.expect(a.atEnd());
}

test "missing timestamps are never reported as exact" {
    var l = try testLedger("One two three.");
    defer l.deinit();
    const seg = try l.openSegment("One two three.");
    try addTone(&l, seg, 1, 300);
    try l.appendWord(seg, .{ .text = "One", .begin_ms = 0, .end_ms = 100 });
    var out: [250]i16 = undefined;
    _ = l.pull(&out);
    try expectHeard(&l, "One", false);
}

test "out of order segments play in order" {
    var l = try testLedger("One. Two.");
    defer l.deinit();
    const first = try l.openSegment("One.");
    _ = try speak(&l, "Two.", true);
    var out: [50]i16 = undefined;
    try testing.expectEqual(0, l.pull(&out));
    try addTone(&l, first, 7, 50);
    l.finishSegment(first);
    try testing.expectEqual(150, l.runwayMs());
    try testing.expectEqual(50, l.pull(&out));
    try testing.expectEqual(7, out[0]);
}

test "resume cuts a torn word and restarts at it" {
    var l = try testLedger("One two three four.");
    defer l.deinit();
    const seg = try speak(&l, "One two", false);
    try addTone(&l, seg, 1, 30);
    try testing.expectEqualStrings(" three four.", l.source.items[try l.resumeFrom()..]);
    try testing.expectEqual(200 + Ledger.resume_pause_ms, l.runwayMs());
    var out: [220]i16 = undefined;
    _ = l.pull(&out);
    try expectHeard(&l, "One two", true);
}
