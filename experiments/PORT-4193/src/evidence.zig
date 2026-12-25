//! Turns a cited answer stream into claims bound to evidence.
//!
//! Text goes to the reader at once. When a sentence and its citation markers
//! are complete, the ledger compares it with the cited source text and
//! reports a verdict with the passage that decided it. The check is local,
//! deterministic and needs no model. It reads only the text the API returned,
//! so a verdict says "the returned source text does (not) back this", never
//! "this is true".
const std = @import("std");
const Source = @import("agent.zig").Source;

pub const Verdict = enum {
    supported,
    /// The cited text gives another number or the opposite direction.
    contradicted,
    /// Another returned source backs it, the cited one does not.
    misattributed,
    /// The cited text does not contain it.
    unsupported,
    /// The marker points to a source the API never returned.
    missing_source,
    /// The source exists but came without text, or its number is ambiguous.
    unverifiable,
    uncited,

    pub fn warns(self: Verdict) bool {
        return switch (self) {
            .supported, .uncited => false,
            else => true,
        };
    }
};

pub const Claim = struct {
    /// Byte range in the full answer text.
    start: usize,
    end: usize,
    text: []const u8,
    verdict: Verdict,
    /// Source that decided the verdict, or that should have been cited.
    source: ?i64 = null,
    quote: []const u8 = "",
};

pub const Sink = struct {
    ctx: *anyopaque,
    on_claim: *const fn (*anyopaque, Claim) anyerror!void,
};

/// `overlap` keeps only the word-overlap score, as an ablation baseline.
pub const Method = enum { full, overlap };

const min_coverage = 0.5;

pub const Ledger = struct {
    arena: std.heap.ArenaAllocator,
    sink: Sink,
    method: Method = .full,
    text: std.ArrayList(u8) = .empty,
    sources: std.ArrayList(Known) = .empty,
    pending: std.ArrayList(Range) = .empty,
    claim_start: usize = 0,
    pos: usize = 0,
    fenced: bool = false,

    const Range = struct { start: usize, end: usize };
    const Known = struct { id: ?i64, url: []const u8, ambiguous: bool = false, title: []const Token, passages: std.ArrayList(Passage) = .empty };
    const Passage = struct { text: []const u8, tokens: []const Token };

    pub fn init(gpa: std.mem.Allocator, sink: Sink) Ledger {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa), .sink = sink };
    }

    pub fn deinit(self: *Ledger) void {
        self.arena.deinit();
    }

    pub fn addSource(self: *Ledger, source: Source) !void {
        const a = self.arena.allocator();
        const known = blk: {
            for (self.sources.items) |*k| {
                if (std.mem.eql(u8, k.url, source.url)) {
                    // Fetched pages extend the text of a search result.
                    if (k.id == null) k.id = source.id;
                    break :blk k;
                }
                if (k.id != null and source.id != null and k.id.? == source.id.?) k.ambiguous = true;
            }
            const title = try a.dupe(u8, source.title);
            try self.sources.append(a, .{ .id = source.id, .url = try a.dupe(u8, source.url), .title = try tokenize(a, title) });
            break :blk &self.sources.items[self.sources.items.len - 1];
        };
        const snippet = try a.dupe(u8, source.snippet);
        var start: usize = 0;
        var i: usize = 0;
        while (i < snippet.len) : (i += 1) {
            if (snippet[i] == '\n' or (isTerminal(snippet, i) and (i + 1 == snippet.len or std.ascii.isWhitespace(snippet[i + 1])))) {
                try addPassage(a, known, snippet[start .. i + 1]);
                start = i + 1;
            }
        }
        try addPassage(a, known, snippet[start..]);
    }

    /// Call after a batch of `addSource` calls, so that a claim that was
    /// waiting is judged against the whole batch.
    pub fn sourcesReady(self: *Ledger) !void {
        try self.flush(0, false);
    }

    fn addPassage(a: std.mem.Allocator, known: *Known, raw: []const u8) !void {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) return;
        try known.passages.append(a, .{ .text = text, .tokens = try tokenize(a, text) });
    }

    pub fn addText(self: *Ledger, delta: []const u8) !void {
        try self.text.appendSlice(self.arena.allocator(), delta);
        const from = self.pending.items.len;
        try self.scan(false);
        try self.flush(from, false);
    }

    /// Call once after the response completed. After a broken stream, do not
    /// call it: the unfinished sentence and unresolved markers stay unjudged.
    pub fn finish(self: *Ledger) !void {
        try self.scan(true);
        if (!self.fenced) try self.close(self.text.items.len);
        try self.flush(0, true);
    }

    /// Advances only over bytes whose role later text cannot change, so the
    /// claims do not depend on how the stream was split.
    fn scan(self: *Ledger, last: bool) !void {
        const t = self.text.items;
        while (self.pos < t.len) {
            const i = self.pos;
            if (i == 0 or t[i - 1] == '\n') {
                const line = t[i..];
                if (line.len < 3 and !last and std.mem.startsWith(u8, "```", line)) return;
                if (std.mem.startsWith(u8, line, "```")) {
                    if (!self.fenced) try self.close(i);
                    self.fenced = !self.fenced;
                    self.pos = i + 3;
                    self.claim_start = self.pos;
                    continue;
                }
            }
            if (self.fenced) {
                self.pos += 1;
                self.claim_start = self.pos;
                continue;
            }
            if (t[i] == '\n') {
                try self.close(i);
                self.pos = i + 1;
                self.claim_start = self.pos;
                continue;
            }
            if (t[i] == '.' or t[i] == '!' or t[i] == '?') {
                if (i + 1 == t.len and !last) return;
                if (isTerminal(t, i)) {
                    const end = trailingMarkers(t, i + 1, last) orelse return;
                    if (end > i + 1 or end == t.len or std.ascii.isWhitespace(t[end])) {
                        try self.close(end);
                        self.pos = end;
                        self.claim_start = end;
                        continue;
                    }
                }
            }
            self.pos += 1;
        }
    }

    fn close(self: *Ledger, end: usize) !void {
        const raw = self.text.items[self.claim_start..end];
        const lead = std.mem.indexOfNone(u8, raw, " \t\r\n*-") orelse return;
        if (raw[lead] == '#') return;
        const trimmed = std.mem.trimEnd(u8, raw, " \t\r\n");
        if (trimmed.len <= lead) return;
        try self.pending.append(self.arena.allocator(), .{ .start = self.claim_start + lead, .end = self.claim_start + trimmed.len });
    }

    /// Reports the claims from index `from` on. A claim whose source has not
    /// arrived stays pending and does not hold back later claims.
    fn flush(self: *Ledger, from: usize, last: bool) !void {
        var kept = from;
        for (self.pending.items[from..]) |r| {
            if (try self.judge(r, last)) |claim| {
                if (claim.end > claim.start) try self.sink.on_claim(self.sink.ctx, claim);
            } else {
                self.pending.items[kept] = r;
                kept += 1;
            }
        }
        self.pending.shrinkRetainingCapacity(kept);
    }

    fn judge(self: *Ledger, r: Range, last: bool) !?Claim {
        var tmp = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer tmp.deinit();
        const a = tmp.allocator();
        const text = self.text.items[r.start..r.end];
        var out: Claim = .{ .start = r.start, .end = r.end, .text = text, .verdict = .uncited };

        var ids: std.ArrayList(i64) = .empty;
        const bare = try stripMarkers(a, text, &ids);
        const tokens = try tokenize(a, bare);
        if (ids.items.len == 0) {
            // Headings, greetings and list labels are not claims.
            if (contentCount(tokens) < 3) out.end = out.start;
            return out;
        }

        var best: Match = .{ .verdict = .missing_source };
        for (ids.items) |id| {
            const src = self.find(id) orelse {
                if (!last) return null;
                continue;
            };
            const m: Match = if (src.ambiguous or src.passages.items.len == 0)
                .{ .verdict = .unverifiable, .source = id }
            else
                try self.compare(a, tokens, src.*);
            if (m.rank() > best.rank()) best = m;
        }
        if (best.verdict == .unsupported or best.verdict == .missing_source) {
            for (self.sources.items) |src| {
                if (src.ambiguous or src.id == null) continue;
                const m = try self.compare(a, tokens, src);
                if (m.verdict == .supported) {
                    best = .{ .verdict = if (best.verdict == .missing_source) .missing_source else .misattributed, .source = m.source, .quote = m.quote };
                    break;
                }
            }
        }
        out.verdict = best.verdict;
        out.source = best.source;
        out.quote = best.quote;
        return out;
    }

    fn find(self: *Ledger, id: i64) ?*Known {
        for (self.sources.items) |*s| if (s.id == id) return s;
        return null;
    }

    const Match = struct {
        verdict: Verdict,
        source: ?i64 = null,
        quote: []const u8 = "",

        fn rank(self: Match) u8 {
            return switch (self.verdict) {
                .supported => 5,
                .contradicted => 4,
                .unsupported => 3,
                .unverifiable => 2,
                else => 0,
            };
        }
    };

    fn compare(self: *Ledger, a: std.mem.Allocator, claim: []const Token, src: Known) !Match {
        // Best passage, or best pair of neighbours when a claim spans two.
        const ps = src.passages.items;
        var best: []const Token = &.{};
        var best_score: f64 = -1;
        var quote: []const u8 = "";
        for (ps, 0..) |p, i| {
            const alone = score(claim, p.tokens);
            if (alone > best_score) {
                best_score = alone;
                best = p.tokens;
                quote = p.text;
            }
            if (i + 1 < ps.len) {
                const pair = try std.mem.concat(a, Token, &.{ p.tokens, ps[i + 1].tokens });
                const both = score(claim, pair) - 0.05;
                if (both > best_score) {
                    best_score = both;
                    best = pair;
                    // Neighbours are slices of one snippet, so the span between them is valid.
                    const from = @intFromPtr(p.text.ptr);
                    const to = @intFromPtr(ps[i + 1].text.ptr) + ps[i + 1].text.len;
                    quote = if (to > from and to - from <= p.text.len + ps[i + 1].text.len + 8) p.text.ptr[0 .. to - from] else p.text;
                }
            }
        }
        const coverage = wordCoverage(claim, best, src.title);
        const out = struct {
            fn f(s: Known, v: Verdict, q: []const u8) Match {
                return .{ .verdict = v, .source = s.id, .quote = q };
            }
        }.f;
        if (self.method == .overlap) return out(src, if (coverage >= min_coverage) .supported else .unsupported, quote);

        if (coverage < min_coverage) return out(src, .unsupported, quote);
        for (claim) |t| {
            if (t.kind != .number) continue;
            if (hasNumber(best, t)) continue;
            for (best) |e| if (e.kind == .number and e.class == t.class) return out(src, .contradicted, quote);
            return out(src, .unsupported, quote);
        }
        for (claim) |t| {
            if (t.kind != .word or !t.name) continue;
            if (hasWord(src.title, t)) continue;
            for (ps) |p| {
                if (hasWord(p.tokens, t)) break;
            } else return out(src, .unsupported, quote);
        }
        if (opposes(claim, best)) return out(src, .contradicted, quote);
        return out(src, .supported, quote);
    }
};

// ---------------------------------------------------------------- segmenting

const abbreviations = [_][]const u8{ "dr", "mr", "mrs", "ms", "st", "vs", "no", "approx", "inc", "ltd", "co", "e.g", "i.e", "u.s", "u.k", "jan", "feb", "aug", "sept", "oct", "nov", "dec" };

fn isTerminal(t: []const u8, i: usize) bool {
    if (t[i] == '!' or t[i] == '?') return true;
    if (t[i] != '.') return false;
    if (i + 1 < t.len and std.ascii.isAlphanumeric(t[i + 1])) return false;
    var s = i;
    while (s > 0 and !std.ascii.isWhitespace(t[s - 1])) s -= 1;
    const word = std.mem.trimStart(u8, t[s..i], "(\"'*");
    if (word.len == 1 and std.ascii.isUpper(word[0])) return false;
    // "2." at the start of a line numbers a list item.
    if ((s == 0 or t[s - 1] == '\n') and word.len > 0 and word.len < 4) {
        if (std.fmt.parseInt(u16, word, 10)) |_| return false else |_| {}
    }
    for (abbreviations) |x| if (std.ascii.eqlIgnoreCase(x, word)) return false;
    return true;
}

/// End of the markers that follow a full stop, or null when more text could
/// still add one. Without markers this is `at`, after closing quotes.
fn trailingMarkers(t: []const u8, at: usize, last: bool) ?usize {
    var end = at;
    while (end < t.len and std.mem.indexOfScalar(u8, "\"')*_", t[end]) != null) end += 1;
    var i = end;
    while (true) {
        while (i < t.len and t[i] == ' ') i += 1;
        if (i == t.len) return if (last) end else null;
        if (t[i] != '[') return end;
        switch (parseMarker(t[i..], null)) {
            .partial => return if (last) end else null,
            .none => return end,
            .len => |n| {
                i += n;
                end = i;
            },
        }
    }
}

const MarkerResult = union(enum) { none, partial, len: usize };

/// `[3]`, `[1, 4]` or `[web:3]`, but not the markdown link `[3](...)`.
/// `sink_ids` may be null when only the length matters.
fn parseMarker(t: []const u8, sink_ids: ?[]i64) MarkerResult {
    std.debug.assert(t[0] == '[');
    var i: usize = 1;
    var count: usize = 0;
    var digits: usize = 0;
    var value: i64 = 0;
    const prefix = "web:";
    while (i < t.len and i < 64) : (i += 1) {
        const c = t[i];
        if (std.ascii.isDigit(c)) {
            digits += 1;
            if (digits > 6) return .none;
            value = value * 10 + (c - '0');
        } else if ((c == ',' or c == ']') and digits > 0) {
            if (sink_ids) |ids| if (count < ids.len) {
                ids[count] = value;
            };
            count += 1;
            digits = 0;
            value = 0;
            if (c == ']') {
                if (i + 1 == t.len) return .partial;
                return if (t[i + 1] == '(') .none else .{ .len = i + 1 };
            }
        } else if (c == ' ' and digits == 0) {
            continue;
        } else if (digits == 0 and std.mem.startsWith(u8, t[i..], prefix)) {
            i += prefix.len - 1;
        } else if (digits == 0 and std.mem.startsWith(u8, prefix, t[i..])) {
            return .partial;
        } else return .none;
    }
    return if (i >= 64) .none else .partial;
}

fn stripMarkers(a: std.mem.Allocator, text: []const u8, ids: *std.ArrayList(i64)) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // A marker that ends the text needs a byte after it to be complete.
    const padded = try std.mem.concat(a, u8, &.{ text, "\n" });
    var code = false;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '`') code = !code;
        if (text[i] == '[' and !code) {
            var found: [32]i64 = @splat(-1);
            switch (parseMarker(padded[i..], &found)) {
                .len => |n| {
                    for (found) |id| if (id >= 0) try ids.append(a, id);
                    try out.append(a, ' ');
                    i += n;
                    continue;
                },
                else => {},
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.items;
}

// ------------------------------------------------------------------ language

const Class = enum { plain, percent, money };
const Axis = enum { amount, speed, access, decision, extreme, order };

const Token = struct {
    kind: enum { word, number },
    /// Lower-case stem for words.
    stem: []const u8 = "",
    stop: bool = false,
    /// Looks like a proper name.
    name: bool = false,
    negates: bool = false,
    axis: ?Axis = null,
    up: bool = false,
    value: f64 = 0,
    /// Size of the last written digit, for matching rounded figures.
    step: f64 = 1,
    class: Class = .plain,
};

const Pole = struct { axis: Axis, up: []const u8, down: []const u8 };
const poles = [_]Pole{
    .{ .axis = .amount, .up = " rose rise rises risen increase increased increases grew grow grown climb climbed higher more greater longer larger raised raise gained up exceeded ", .down = " fell fall falls fallen decrease decreased decreases decline declined shrank shrink drop dropped lower less fewer shorter smaller lowered down below " },
    .{ .axis = .speed, .up = " faster quicker ", .down = " slower " },
    .{ .axis = .access, .up = " open opens opened reopened reopen ", .down = " closed closes close shut " },
    .{ .axis = .decision, .up = " approve approved approves accept accepted allow allowed ", .down = " reject rejected rejects refuse refused ban banned " },
    .{ .axis = .extreme, .up = " largest biggest highest most longest ", .down = " smallest lowest least shortest " },
    .{ .axis = .order, .up = " after ", .down = " before " },
};
const negators = " no not never without none cannot nor neither ";
const stopwords = " a an the of in on at to for from by with and or but as is are was were be been being it its this that these those their his her they them he she we you i will would can could should may might has have had do does did than then there which who whose when while where also about roughly around nearly approximately some such into over between per each all both only just very s if so because since until during according said says ";
const small_numbers = [_][]const u8{ "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve" };

fn inList(list: []const u8, word: []const u8) bool {
    var buf: [40]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, " {s} ", .{word}) catch return false;
    return std.mem.indexOf(u8, list, key) != null;
}

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Token slices live in `a`.
fn tokenize(a: std.mem.Allocator, text: []const u8) ![]const Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var first_word = true;
    while (i < text.len) {
        if (std.ascii.isDigit(text[i])) {
            try out.append(a, number(text, &i));
            first_word = false;
            continue;
        }
        if (!wordByte(text[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and (wordByte(text[i]) or (text[i] == '\'' and i + 1 < text.len and wordByte(text[i + 1])))) i += 1;
        var word = text[start..i];
        const negates = std.ascii.endsWithIgnoreCase(word, "n't");
        if (std.ascii.endsWithIgnoreCase(word, "'s")) word = word[0 .. word.len - 2];
        const lower = try std.ascii.allocLowerString(a, word);
        for (small_numbers, 2..) |n, v| {
            if (std.mem.eql(u8, n, lower)) {
                try out.append(a, .{ .kind = .number, .value = @floatFromInt(v) });
                break;
            }
        } else {
            var tok: Token = .{ .kind = .word, .stem = stemOf(lower), .stop = inList(stopwords, lower) };
            tok.negates = negates or inList(negators, lower);
            if (tok.negates) tok.stop = true;
            for (poles) |p| {
                const up = inList(p.up, lower);
                if (up or inList(p.down, lower)) {
                    tok.axis = p.axis;
                    tok.up = up;
                }
            }
            var inner_upper: usize = 0;
            for (word[1..]) |c| inner_upper += @intFromBool(std.ascii.isUpper(c));
            const acronym = inner_upper + 1 == word.len;
            tok.name = std.ascii.isUpper(word[0]) and word.len > 1 and !tok.stop and !acronym and (!first_word or inner_upper > 0);
            try out.append(a, tok);
        }
        first_word = false;
    }
    return out.items;
}

fn number(text: []const u8, pos: *usize) Token {
    const start = pos.*;
    var i = start;
    var value: f64 = 0;
    var step: f64 = 1;
    var fraction = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (std.ascii.isDigit(c)) {
            if (fraction) {
                step /= 10;
                value += step * @as(f64, @floatFromInt(c - '0'));
            } else value = value * 10 + @as(f64, @floatFromInt(c - '0'));
        } else if (c == ',' and !fraction and i + 3 < text.len and std.ascii.isDigit(text[i + 1]) and std.ascii.isDigit(text[i + 2]) and std.ascii.isDigit(text[i + 3])) {
            continue;
        } else if (c == '.' and !fraction and i + 1 < text.len and std.ascii.isDigit(text[i + 1])) {
            fraction = true;
        } else break;
    }
    // Trailing zeros of a whole number are treated as rounding.
    if (!fraction and value > 0) {
        while (@mod(value, step * 10) == 0) step *= 10;
    }
    var tok: Token = .{ .kind = .number, .value = value, .step = step };
    if (start > 0 and text[start - 1] == '$') tok.class = .money;
    if (start >= 2 and (std.mem.eql(u8, text[start - 2 .. start], "\u{a3}") or (start >= 3 and std.mem.eql(u8, text[start - 3 .. start], "\u{20ac}")))) tok.class = .money;
    if (i < text.len and text[i] == '%') {
        tok.class = .percent;
        i += 1;
    } else {
        var j = i;
        while (j < text.len and text[j] == ' ') j += 1;
        const units = [_]struct { []const u8, f64 }{ .{ "thousand", 1e3 }, .{ "million", 1e6 }, .{ "billion", 1e9 }, .{ "trillion", 1e12 }, .{ "bn", 1e9 }, .{ "m", 1e6 }, .{ "k", 1e3 }, .{ "percent", 0 }, .{ "per cent", 0 } };
        for (units) |u| {
            // One-letter factors only right after a sum of money: "5 m" is a length.
            if (u[0].len == 1 and !(tok.class == .money and j == i)) continue;
            if (j + u[0].len > text.len or !std.ascii.eqlIgnoreCase(text[j .. j + u[0].len], u[0])) continue;
            if (j + u[0].len < text.len and wordByte(text[j + u[0].len])) continue;
            if (u[1] == 0) tok.class = .percent else {
                tok.value *= u[1];
                tok.step *= u[1];
            }
            i = j + u[0].len;
            break;
        }
    }
    pos.* = i;
    return tok;
}

fn stemOf(word: []const u8) []const u8 {
    for ([_][]const u8{ "ing", "ied", "ies", "ed", "es", "ly", "s" }) |suffix| {
        if (word.len >= suffix.len + 4 and std.mem.endsWith(u8, word, suffix)) return word[0 .. word.len - suffix.len];
    }
    return word;
}

fn sameWord(x: Token, y: Token) bool {
    if (x.kind != .word or y.kind != .word) return false;
    if (x.axis != null and y.axis != null and x.axis.? == y.axis.?) return x.up == y.up;
    if (std.mem.eql(u8, x.stem, y.stem)) return true;
    const common = std.mem.indexOfDiff(u8, x.stem, y.stem) orelse x.stem.len;
    return common >= 5 and common * 10 >= 6 * @max(x.stem.len, y.stem.len);
}

fn hasWord(tokens: []const Token, w: Token) bool {
    for (tokens) |t| if (sameWord(t, w)) return true;
    return false;
}

/// Equal, or the claim is a correct rounding of the source figure.
fn hasNumber(tokens: []const Token, n: Token) bool {
    for (tokens) |t| {
        if (t.kind != .number or t.class != n.class) continue;
        if (@abs(t.value - n.value) <= 1e-9 * @max(1, @abs(t.value))) return true;
        const digits = n.value / n.step;
        if (digits >= 10 and t.step < n.step and @abs(t.value - n.value) <= n.step / 2) return true;
    }
    return false;
}

fn contentCount(tokens: []const Token) usize {
    var n: usize = 0;
    for (tokens) |t| n += @intFromBool(t.kind == .number or !t.stop);
    return n;
}

/// Passage choice: words and numbers count alike.
fn score(claim: []const Token, evidence: []const Token) f64 {
    var hit: f64 = 0;
    var all: f64 = 0;
    for (claim) |t| {
        if (t.kind == .word and t.stop) continue;
        all += 1;
        if (if (t.kind == .number) hasNumber(evidence, t) else hasWord(evidence, t)) hit += 1;
    }
    return if (all == 0) 0 else hit / all;
}

/// Share of the claim's content words found. Direction words are left to
/// `opposes`, numbers to `hasNumber`.
fn wordCoverage(claim: []const Token, evidence: []const Token, title: []const Token) f64 {
    var hit: f64 = 0;
    var all: f64 = 0;
    for (claim) |t| {
        if (t.kind != .word or t.stop or t.axis != null) continue;
        all += 1;
        if (hasWord(evidence, t) or hasWord(title, t)) hit += 1;
    }
    return if (all == 0) 1 else hit / all;
}

fn opposes(claim: []const Token, evidence: []const Token) bool {
    for (claim) |t| {
        const axis = t.axis orelse continue;
        var same = false;
        var opposite = false;
        for (evidence) |e| {
            if (e.axis == null or e.axis.? != axis) continue;
            if (e.up == t.up) same = true else opposite = true;
        }
        if (opposite and !same) return true;
    }
    var claim_no: usize = 0;
    var evidence_no: usize = 0;
    for (claim) |t| claim_no += @intFromBool(t.negates);
    for (evidence) |t| evidence_no += @intFromBool(t.negates);
    return (claim_no == 0) != (evidence_no == 0);
}
