//! Replicate HTTP contract used by both candidates: request shape and dates.
const std = @import("std");
const HttpClient = @import("provider-utils").HttpClient;

pub const Config = struct {
    base_url: []const u8,
    api_key: []const u8,
    http: HttpClient,
    io: std.Io,
    create_timeout_ms: u64,
    read_timeout_ms: u64 = 5000,
};

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

pub fn sleepMs(io: std.Io, ms: u64) void {
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// Official models post to their own endpoint; pinned versions to /predictions.
pub fn createRequest(a: std.mem.Allocator, cfg: Config, model: []const u8, input: std.json.Value, prefer_wait_s: ?u32) !HttpClient.Request {
    var headers: std.ArrayList(HttpClient.Header) = .empty;
    try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{cfg.api_key}) });
    try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
    if (prefer_wait_s) |s| try headers.append(a, .{ .name = "Prefer", .value = try std.fmt.allocPrint(a, "wait={d}", .{s}) });
    const colon = std.mem.indexOfScalar(u8, model, ':');
    return .{
        .method = .POST,
        .url = if (colon == null)
            try std.fmt.allocPrint(a, "{s}/models/{s}/predictions", .{ cfg.base_url, model })
        else
            try std.fmt.allocPrint(a, "{s}/predictions", .{cfg.base_url}),
        .headers = headers.items,
        .body = if (colon) |c|
            try std.json.Stringify.valueAlloc(a, .{ .version = model[c + 1 ..], .input = input }, .{})
        else
            try std.json.Stringify.valueAlloc(a, .{ .input = input }, .{}),
        .timeout_ms = cfg.create_timeout_ms,
    };
}

pub fn getRequest(a: std.mem.Allocator, cfg: Config, url: []const u8) !HttpClient.Request {
    const headers = try a.alloc(HttpClient.Header, 1);
    headers[0] = .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{cfg.api_key}) };
    return .{ .method = .GET, .url = url, .headers = headers, .timeout_ms = cfg.read_timeout_ms };
}

/// Output files live on a different host, so they never see the API token.
pub fn downloadRequest(cfg: Config, url: []const u8) HttpClient.Request {
    return .{ .method = .GET, .url = url, .headers = &.{}, .timeout_ms = cfg.read_timeout_ms };
}

pub fn getString(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const field = v.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

/// `output` is a URL or an array of URLs.
pub fn outputUrls(a: std.mem.Allocator, prediction: std.json.Value) ![]const []const u8 {
    var urls: std.ArrayList([]const u8) = .empty;
    const out = if (prediction == .object) prediction.object.get("output") orelse .null else .null;
    switch (out) {
        .string => |s| try urls.append(a, try a.dupe(u8, s)),
        .array => |items| for (items.items) |i| {
            if (i == .string) try urls.append(a, try a.dupe(u8, i.string));
        },
        else => {},
    }
    return urls.items;
}

pub const Phase = enum { running, succeeded, failed };
pub fn phase(prediction: std.json.Value) Phase {
    const s = getString(prediction, "status") orelse return .running;
    if (std.mem.eql(u8, s, "succeeded")) return .succeeded;
    if (std.mem.eql(u8, s, "failed") or std.mem.eql(u8, s, "canceled")) return .failed;
    return .running;
}

fn epochMs(y: i64, m: i64, d: i64, hh: i64, mm: i64, ss: i64, ms: i64) i64 {
    // Days since 1970-01-01, counting years from March so leap days fall last.
    const yy = if (m <= 2) y - 1 else y;
    const mp = @mod(m + 9, 12);
    const days = 365 * yy + @divFloor(yy, 4) - @divFloor(yy, 100) + @divFloor(yy, 400) + @divFloor(153 * mp + 2, 5) + d - 1 - 719468;
    return (((days * 24 + hh) * 60 + mm) * 60 + ss) * 1000 + ms;
}

fn num(s: []const u8) ?i64 {
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// 2026-01-31T12:34:56[.123456]Z
pub fn parseIso(s: []const u8) ?i64 {
    if (s.len < 20) return null;
    var ms: i64 = 0;
    if (s[19] == '.') {
        var scale: i64 = 100;
        for (s[20..]) |c| {
            if (!std.ascii.isDigit(c) or scale == 0) break;
            ms += (c - '0') * scale;
            scale = @divFloor(scale, 10);
        }
    }
    return epochMs(num(s[0..4]) orelse return null, num(s[5..7]) orelse return null, num(s[8..10]) orelse return null, num(s[11..13]) orelse return null, num(s[14..16]) orelse return null, num(s[17..19]) orelse return null, ms);
}

/// Sat, 31 Jan 2026 12:34:56 GMT
pub fn parseHttpDate(s: []const u8) ?i64 {
    if (s.len < 25) return null;
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const m = std.mem.indexOf(u8, months, s[8..11]) orelse return null;
    return epochMs(num(s[12..16]) orelse return null, @intCast(m / 3 + 1), num(s[5..7]) orelse return null, num(s[17..19]) orelse return null, num(s[20..22]) orelse return null, num(s[23..25]) orelse return null, 0);
}

test "dates agree across formats" {
    try std.testing.expectEqual(@as(?i64, 0), parseIso("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 951827696123), parseIso("2000-02-29T12:34:56.123456Z"));
    try std.testing.expectEqual(@as(?i64, 951827696000), parseHttpDate("Tue, 29 Feb 2000 12:34:56 GMT"));
    try std.testing.expectEqual(@as(?i64, null), parseIso("garbage"));
}
