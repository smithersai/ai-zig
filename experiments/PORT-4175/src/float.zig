//! Correctly rounded decimal -> f32 for JSON numbers.
//!
//! An f32 keeps 24 of the 53 bits an f64 carries. We therefore evaluate the
//! decimal cheaply in f64, widen the result by more than the worst-case error,
//! and round both ends of that interval to f32. Rounding is monotone, so when
//! both ends agree the shared value *is* the correctly rounded answer. When
//! they disagree (the decimal sits next to a rounding boundary) we fall back to
//! `std.fmt.parseFloat`.
//!
//! Error budget, relative: digits past the 19th < 1e-18, u64 -> f64 2^-53,
//! one multiply/divide by an exact power of ten 2^-53, one multiply by the
//! interval factor 2^-53. The sum is below 2^-51; the interval is +-2^-50.
const std = @import("std");

pub const Error = error{ InvalidNumber, NonFinite };
pub const Parsed = struct { value: f32, len: usize };

/// Powers of ten that f64 represents exactly.
const p10 = [_]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

inline fn digit(c: u8) ?u8 {
    const d = c -% '0';
    return if (d < 10) d else null;
}

/// Eight ASCII digits, most significant first, or null.
inline fn eight(b: *const [8]u8) ?u64 {
    var v = std.mem.readInt(u64, b, .little);
    if (((v & 0xF0F0F0F0F0F0F0F0) | (((v +% 0x0606060606060606) & 0xF0F0F0F0F0F0F0F0) >> 4)) != 0x3333333333333333) return null;
    v -%= 0x3030303030303030;
    v = v *% 10 +% (v >> 8);
    return (((v & 0x000000FF000000FF) *% 0x000F424000000064) +% (((v >> 16) & 0x000000FF000000FF) *% 0x0000271000000001)) >> 32;
}

/// Parses the JSON number at the start of `s`. Bytes after it are ignored, so
/// the caller must check the delimiter and that `s` was not cut mid-number.
pub fn parse(s: []const u8) Error!Parsed {
    var i: usize = 0;
    var w: u64 = 0;
    var kept: u32 = 0; // significant digits accumulated in w
    var exp: i64 = 0;
    const neg = s.len > 0 and s[0] == '-';
    if (neg) i = 1;

    const int_start = i;
    while (i < s.len) : (i += 1) {
        const d = digit(s[i]) orelse break;
        if (kept < 19) {
            w = w * 10 + d;
            if (w != 0) kept += 1;
        } else exp += 1;
    }
    const int_len = i - int_start;
    if (int_len == 0) return error.InvalidNumber;
    if (int_len > 1 and s[int_start] == '0') return error.InvalidNumber;

    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i + 8 <= s.len and kept <= 11) {
            const v = eight(s[i..][0..8]) orelse break;
            const was_zero = w == 0;
            w = w * 100_000_000 + v;
            kept = if (!was_zero) kept + 8 else if (v == 0) 0 else std.math.log10_int(v) + 1;
            exp -= 8;
            i += 8;
        }
        while (i < s.len) : (i += 1) {
            const d = digit(s[i]) orelse break;
            if (kept < 19) {
                w = w * 10 + d;
                if (w != 0) kept += 1;
                exp -= 1;
            }
        }
        if (i == frac_start) return error.InvalidNumber;
    }

    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        var eneg = false;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) {
            eneg = s[i] == '-';
            i += 1;
        }
        const exp_start = i;
        var e: i64 = 0;
        while (i < s.len) : (i += 1) {
            const d = digit(s[i]) orelse break;
            if (e < 100_000) e = e * 10 + d;
        }
        if (i == exp_start) return error.InvalidNumber;
        exp += if (eneg) -e else e;
    }

    if (w == 0) return .{ .value = if (neg) -0.0 else 0.0, .len = i };
    if (exp >= -22 and exp <= 22) {
        const base: f64 = @floatFromInt(w);
        const v = if (exp < 0) base / p10[@intCast(-exp)] else base * p10[@intCast(exp)];
        const lo: f32 = @floatCast(v * (1.0 - 0x1p-50));
        const hi: f32 = @floatCast(v * (1.0 + 0x1p-50));
        if (lo == hi and std.math.isFinite(lo)) return .{ .value = if (neg) -lo else lo, .len = i };
    }
    const slow = std.fmt.parseFloat(f32, s[0..i]) catch return error.InvalidNumber;
    if (!std.math.isFinite(slow)) return error.NonFinite;
    return .{ .value = slow, .len = i };
}

fn expectSame(s: []const u8) !void {
    const want = try std.fmt.parseFloat(f32, s);
    const got = try parse(s);
    try std.testing.expectEqual(s.len, got.len);
    try std.testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got.value)));
}

test "edge values match std.fmt.parseFloat bit for bit" {
    for ([_][]const u8{
        "0",                                      "-0",                                                   "0.0",
        "-0.0e5",                                 "1",                                                    "123456789012345678901234567890",
        "16777217",                               "16777217.0000000000000000000000000000000000000000001", "16777216.9999999999999999999999999999999",
        "16777219",                               "1.17549435e-38",                                       "1e-45",
        "7.006492321624085e-46",                  "7.006492321624086e-46",                                "3.4028234663852886e38",
        "3.4028235e38",                           "0.00000000000000000000000000000000000000000000001",    "0.060449741780757904",
        "0.000000001234567890123456789012345678", "1e22",                                                 "1e23",
        "100000000000000000000000",               "1E+2",                                                 "1e-22",
    }) |s| try expectSame(s);
}

test "random values, including decimals placed on f32 rounding boundaries" {
    var prng = std.Random.DefaultPrng.init(4175);
    const r = prng.random();
    var buf: [512]u8 = undefined;
    for (0..200_000) |n| {
        const bits = r.int(u32) & 0x7fffffff;
        const f: f32 = @bitCast(if (n % 2 == 0) bits else 0x38000000 + bits % 0x08000000);
        if (!std.math.isFinite(f)) continue;
        const next: f32 = @bitCast(@as(u32, @bitCast(f)) + 1);
        if (!std.math.isFinite(next)) continue;
        const mid = (@as(f64, f) + @as(f64, next)) / 2;
        const v: f64 = switch (n % 5) {
            0 => f,
            1 => mid,
            2 => std.math.nextAfter(f64, mid, 0),
            3 => std.math.nextAfter(f64, mid, 1e300),
            else => @as(f64, f) * (1 + r.float(f64) * 1e-7),
        };
        try expectSame(try std.fmt.bufPrint(&buf, "{e}", .{v}));
        try expectSame(try std.fmt.bufPrint(&buf, "{d}", .{v}));
    }
}

test "rejects what JSON rejects" {
    for ([_][]const u8{ "", "-", "+1", ".5", "1.", "1e", "1e+", "01", "-01", "NaN", "Infinity" }) |s|
        try std.testing.expectError(error.InvalidNumber, parse(s));
    try std.testing.expectError(error.NonFinite, parse("1e39"));
}
