//! Decodes a Vertex `:predict` embedding response straight into an f32 matrix.
//!
//! The body is never materialised: numbers go from the reader's buffer to their
//! final slot in `rows`. Memory use is independent of the response size, and a
//! row is accepted only when it has exactly `dim` finite values.
const std = @import("std");
const float = @import("float.zig");
const Reader = std.Io.Reader;

pub const RowInfo = struct { tokens: u32 = 0, truncated: bool = false };

pub const Error = error{
    ReadFailed,
    InvalidJson,
    RowCountMismatch,
    DimensionMismatch,
    MissingValues,
    NonFinite,
};

/// Longest number accepted; also the reader buffer this parser needs.
pub const min_buffer = 128;
const max_depth = 64;

/// Length of the JSON whitespace at the start of `s`.
fn blanks(s: []const u8) usize {
    var at: usize = 0;
    while (at + 16 <= s.len) {
        const v: @Vector(16, u8) = s[at..][0..16].*;
        const ink: u16 = @bitCast(v != @as(@Vector(16, u8), @splat(' ')));
        at += @ctz(ink);
        if (ink == 0) continue;
        if (s[at] != '\n' and s[at] != '\r' and s[at] != '\t') return at;
        at += 1;
    }
    while (at < s.len and (s[at] == ' ' or s[at] == '\n' or s[at] == '\r' or s[at] == '\t')) at += 1;
    return at;
}

const Parser = struct {
    r: *Reader,

    /// Buffered bytes: at least `min_buffer` of them unless the body ends first.
    fn window(p: Parser) Error![]const u8 {
        if (p.r.bufferedLen() < min_buffer) p.r.fill(min_buffer) catch |e| switch (e) {
            error.EndOfStream => {},
            error.ReadFailed => return error.ReadFailed,
        };
        return p.r.buffered();
    }

    fn byte(p: Parser) Error!u8 {
        const b = p.r.buffered();
        if (b.len > 0) {
            p.r.toss(1);
            return b[0];
        }
        return p.r.takeByte() catch |e| switch (e) {
            error.EndOfStream => error.InvalidJson,
            error.ReadFailed => error.ReadFailed,
        };
    }

    fn peekDigit(p: Parser) Error!?u8 {
        const w = try p.window();
        return if (w.len > 0 and std.ascii.isDigit(w[0])) w[0] - '0' else null;
    }

    /// Next byte after whitespace, consumed.
    fn token(p: Parser) Error!u8 {
        while (true) switch (try p.byte()) {
            ' ', '\t', '\r', '\n' => {},
            else => |c| return c,
        };
    }

    fn expect(p: Parser, c: u8) Error!void {
        if (try p.token() != c) return error.InvalidJson;
    }

    /// Consumes a string whose opening quote was already read. Returns the text
    /// when it is short and free of escapes, which covers every key we act on.
    fn string(p: Parser, buf: *[32]u8) Error![]const u8 {
        var n: usize = 0;
        var plain = true;
        while (true) switch (try p.byte()) {
            '"' => return if (plain) buf[0..n] else "",
            '\\' => {
                plain = false;
                switch (try p.byte()) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                    'u' => for (0..4) |_| {
                        if (!std.ascii.isHex(try p.byte())) return error.InvalidJson;
                    },
                    else => return error.InvalidJson,
                }
            },
            0...0x1f => return error.InvalidJson,
            else => |c| {
                if (n < buf.len) {
                    buf[n] = c;
                    n += 1;
                } else plain = false;
            },
        };
    }

    fn number(p: Parser) Error!f32 {
        const w = try p.window();
        const n = float.parse(w) catch |e| return switch (e) {
            error.InvalidNumber => error.InvalidJson,
            error.NonFinite => error.NonFinite,
        };
        // A number touching the end of the window was cut (or is absurdly long).
        if (n.len == w.len) return error.InvalidJson;
        p.r.toss(n.len);
        return n.value;
    }

    fn literal(p: Parser, rest: []const u8) Error!void {
        for (rest) |c| if (try p.byte() != c) return error.InvalidJson;
    }

    /// Skips the value starting with `first`.
    fn skip(p: Parser, first: u8, depth: usize) Error!void {
        if (depth == max_depth) return error.InvalidJson;
        var buf: [32]u8 = undefined;
        switch (first) {
            '"' => _ = try p.string(&buf),
            't' => try p.literal("rue"),
            'f' => try p.literal("alse"),
            'n' => try p.literal("ull"),
            '-', '0'...'9' => {
                // `first` is consumed; validate shape without its magnitude.
                var tmp: [min_buffer + 1]u8 = undefined;
                const w = try p.window();
                const take = @min(w.len, min_buffer);
                tmp[0] = first;
                @memcpy(tmp[1..][0..take], w[0..take]);
                const n = float.parse(tmp[0 .. take + 1]) catch |e| switch (e) {
                    error.NonFinite => return error.NonFinite,
                    error.InvalidNumber => return error.InvalidJson,
                };
                if (n.len == take + 1) return error.InvalidJson;
                p.r.toss(n.len - 1);
            },
            '[' => {
                var c = try p.token();
                if (c == ']') return;
                while (true) {
                    try p.skip(c, depth + 1);
                    if (!try p.more(']')) return;
                    c = try p.token();
                }
            },
            '{' => {
                var it: Object = .{ .p = p };
                while (try it.next(&buf)) |_| try p.skip(try p.token(), depth + 1);
            },
            else => return error.InvalidJson,
        }
    }

    /// After an element: true on a comma, false on `close`.
    fn more(p: Parser, close: u8) Error!bool {
        const c = try p.token();
        if (c == ',') return true;
        return if (c == close) false else error.InvalidJson;
    }

    fn values(p: Parser, row: []f32) Error!void {
        const r = p.r;
        for (row, 0..) |*slot, i| {
            const last = i + 1 == row.len;
            // Usually whitespace, number and delimiter are buffered together.
            const w = r.buffered();
            if (w.len >= min_buffer) {
                const at = blanks(w);
                if (float.parse(w[at..])) |n| {
                    const end = at + n.len;
                    if (end < w.len and w[end] == @as(u8, if (last) ']' else ',')) {
                        slot.* = n.value;
                        r.toss(end + 1);
                        continue;
                    }
                } else |_| {}
            }
            // Anything else, errors included, takes the careful way.
            while (true) {
                const b = try p.window();
                const at = blanks(b);
                r.toss(at);
                if (at < b.len and b[at] == ']') return error.DimensionMismatch;
                if (at < b.len or b.len == 0) break;
            }
            slot.* = try p.number();
            const c = try p.token();
            if (!last) {
                if (c == ']') return error.DimensionMismatch;
                if (c != ',') return error.InvalidJson;
            } else if (c == ',') return error.DimensionMismatch else if (c != ']') return error.InvalidJson;
        }
    }

    fn prediction(p: Parser, row: []f32, info: *RowInfo) Error!void {
        var buf: [32]u8 = undefined;
        var seen = false;
        info.* = .{};
        try p.expect('{');
        var it: Object = .{ .p = p };
        while (try it.next(&buf)) |key| {
            const first = try p.token();
            if (!std.mem.eql(u8, key, "embeddings")) {
                try p.skip(first, 0);
                continue;
            }
            if (first != '{') return error.MissingValues;
            var emb: Object = .{ .p = p };
            while (try emb.next(&buf)) |k| {
                const c = try p.token();
                if (std.mem.eql(u8, k, "values")) {
                    if (c != '[' or seen) return error.MissingValues;
                    try p.values(row);
                    seen = true;
                } else if (std.mem.eql(u8, k, "statistics") and c == '{') {
                    try p.statistics(info);
                } else try p.skip(c, 0);
            }
        }
        if (!seen) return error.MissingValues;
    }

    fn statistics(p: Parser, info: *RowInfo) Error!void {
        var buf: [32]u8 = undefined;
        var it: Object = .{ .p = p };
        while (try it.next(&buf)) |key| {
            const is_count = std.mem.eql(u8, key, "token_count");
            const is_truncated = std.mem.eql(u8, key, "truncated");
            const c = try p.token();
            if (is_count and c >= '0' and c <= '9') {
                // Vertex sends this as an integer or as e.g. `6.0`.
                var v: u64 = c - '0';
                while (try p.peekDigit()) |d| {
                    v = @min(v * 10 + d, std.math.maxInt(u32));
                    p.r.toss(1);
                }
                const w = try p.window();
                if (w.len > 0 and w[0] == '.') {
                    p.r.toss(1);
                    while (try p.peekDigit()) |_| p.r.toss(1);
                }
                info.tokens = @intCast(v);
            } else {
                if (is_truncated) info.truncated = c == 't';
                try p.skip(c, 0);
            }
        }
    }
};

/// Iterates the keys of an object whose `{` was consumed. The caller must
/// consume each value before asking for the next key.
const Object = struct {
    p: Parser,
    started: bool = false,

    fn next(o: *Object, buf: *[32]u8) Error!?[]const u8 {
        var c = try o.p.token();
        if (o.started) {
            if (c == '}') return null;
            if (c != ',') return error.InvalidJson;
            c = try o.p.token();
        } else if (c == '}') return null;
        o.started = true;
        if (c != '"') return error.InvalidJson;
        const key = try o.p.string(buf);
        try o.p.expect(':');
        return key;
    }
};

/// Reads one whole response. `rows` holds `infos.len` rows of `dim` values.
/// On error `rows` holds garbage and nothing in it may be used.
pub fn decode(r: *Reader, rows: []f32, dim: usize, infos: []RowInfo) Error!void {
    std.debug.assert(rows.len == dim * infos.len);
    std.debug.assert(r.buffer.len >= min_buffer);
    const p: Parser = .{ .r = r };
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    var seen = false;
    try p.expect('{');
    var it: Object = .{ .p = p };
    while (try it.next(&buf)) |key| {
        const first = try p.token();
        if (!std.mem.eql(u8, key, "predictions")) {
            try p.skip(first, 0);
            continue;
        }
        if (first != '[' or seen) return error.InvalidJson;
        seen = true;
        if (infos.len == 0) return error.RowCountMismatch;
        while (true) : (n += 1) {
            if (n == infos.len) return error.RowCountMismatch;
            try p.prediction(rows[n * dim ..][0..dim], &infos[n]);
            if (!try p.more(']')) break;
        }
        n += 1;
    }
    if (n != infos.len) return error.RowCountMismatch;
    // Only whitespace may follow; this also drains the body for connection reuse.
    while (true) {
        const w = try p.window();
        if (w.len == 0) return;
        for (w) |c| if (!std.ascii.isWhitespace(c)) return error.InvalidJson;
        r.toss(w.len);
    }
}

const testing = std.testing;

/// Hands out `step` bytes per read so tokens straddle every buffer boundary.
const Trickle = struct {
    data: []const u8,
    step: usize,
    reader: Reader,

    fn init(data: []const u8, step: usize, buffer: []u8) Trickle {
        return .{ .data = data, .step = step, .reader = .{
            .buffer = buffer,
            .seek = 0,
            .end = 0,
            .vtable = &.{ .stream = stream },
        } };
    }

    fn stream(r: *Reader, w: *std.Io.Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const t: *Trickle = @fieldParentPtr("reader", r);
        if (t.data.len == 0) return error.EndOfStream;
        const n = try w.write(limit.sliceConst(t.data[0..@min(t.step, t.data.len)]));
        t.data = t.data[n..];
        return n;
    }
};

fn decodeAt(json: []const u8, step: usize, rows: []f32, dim: usize, infos: []RowInfo) Error!void {
    var buffer: [min_buffer]u8 = undefined;
    var t = Trickle.init(json, step, &buffer);
    return decode(&t.reader, rows, dim, infos);
}

const two_rows =
    \\{ "predictions": [
    \\  {"embeddings": {"statistics": {"truncated": false, "token_count": 6}, "values": [ -0.060449741780757904, 1.5e-3 ]}},
    \\  {"extra": {"a": [1, {"b": null}, "x\"]"], "c": true}, "embeddings": {"values": [0,
    \\ -2], "statistics": {"token_count": 12.0, "truncated": true}}}
    \\], "metadata": {"billableCharacterCount": 9}, "deployedModelId": "\u00e9" }
    \\
;

test "decodes at every chunk size" {
    for (1..two_rows.len + 1) |step| {
        var rows: [4]f32 = undefined;
        var infos: [2]RowInfo = undefined;
        try decodeAt(two_rows, step, &rows, 2, &infos);
        try testing.expectEqualSlices(f32, &.{ -0.060449741780757904, 1.5e-3, 0, -2 }, &rows);
        try testing.expectEqual(RowInfo{ .tokens = 6 }, infos[0]);
        try testing.expectEqual(RowInfo{ .tokens = 12, .truncated = true }, infos[1]);
    }
}

test "every truncation of a valid body is an error" {
    const body = std.mem.trimEnd(u8, two_rows, " \n");
    for (0..body.len) |cut| {
        var rows: [4]f32 = undefined;
        var infos: [2]RowInfo = undefined;
        if (decodeAt(body[0..cut], 7, &rows, 2, &infos)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "wrong shapes are errors, never partial success" {
    const cases = [_]struct { []const u8, Error }{
        .{ "{}", error.RowCountMismatch },
        .{
            \\{"error":{"code":429,"message":"quota","status":"RESOURCE_EXHAUSTED"}}
            ,
            error.RowCountMismatch,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[1,2]}}]}
            ,
            error.RowCountMismatch,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[1,2]}},{"embeddings":{"values":[1,2]}},{"embeddings":{"values":[1,2]}}]}
            ,
            error.RowCountMismatch,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[1,2]}},{"embeddings":{"values":[1]}}]}
            ,
            error.DimensionMismatch,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[1,2,3]}},{"embeddings":{"values":[1,2]}}]}
            ,
            error.DimensionMismatch,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[]}},{"embeddings":{"values":[1,2]}}]}
            ,
            error.DimensionMismatch,
        },
        .{
            \\{"predictions":[{"embeddings":{}},{"embeddings":{"values":[1,2]}}]}
            ,
            error.MissingValues,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[1,NaN]}},{"embeddings":{"values":[1,2]}}]}
            ,
            error.InvalidJson,
        },
        .{
            \\{"predictions":[{"embeddings":{"values":[1,1e99]}},{"embeddings":{"values":[1,2]}}]}
            ,
            error.NonFinite,
        },
        .{ two_rows ++ "x", error.InvalidJson },
    };
    for (cases) |c| {
        var rows: [4]f32 = undefined;
        var infos: [2]RowInfo = undefined;
        try testing.expectError(c[1], decodeAt(c[0], 5, &rows, 2, &infos));
    }
}
