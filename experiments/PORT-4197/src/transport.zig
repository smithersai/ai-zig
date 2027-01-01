//! Implementation of the SDK's own `HttpClient` interface that both candidate
//! designs share, so neither wins because of its transport. Unlike the
//! SDK's `StdHttpClient` it honours `timeout_ms`, returns response headers,
//! rejects truncated bodies and pools connections across threads.
const std = @import("std");
const HttpClient = @import("provider-utils").HttpClient;

pub const Transport = struct {
    client: std.http.Client,
    io: std.Io,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Transport {
        return .{ .client = .{ .allocator = gpa, .io = io }, .io = io };
    }

    pub fn asInterface(self: *Transport) HttpClient {
        return .{ .vtable = &.{ .request = request, .requestStreaming = streaming, .cancel = null }, .impl = self };
    }

    const Fetched = struct { status: u16, headers: []HttpClient.Header, body: []u8 };
    const Race = union(enum) { fetched: anyerror!Fetched, timer: std.Io.Cancelable!void };

    fn request(
        impl: *anyopaque,
        req: HttpClient.Request,
        allocator: std.mem.Allocator,
        on_response: *const fn (?*anyopaque, HttpClient.Response) void,
        on_error: *const fn (?*anyopaque, HttpClient.HttpError) void,
        ctx: ?*anyopaque,
    ) void {
        const self: *Transport = @ptrCast(@alignCast(impl));
        const got = self.race(req, allocator) catch |err| {
            on_error(ctx, .{
                .kind = if (err == error.Timeout) .timeout else .connection_failed,
                .message = @errorName(err),
            });
            return;
        };
        on_response(ctx, .{ .status_code = got.status, .headers = got.headers, .body = got.body });
    }

    fn race(self: *Transport, req: HttpClient.Request, a: std.mem.Allocator) !Fetched {
        const ms = req.timeout_ms orelse return self.fetch(req, a);
        var buf: [2]Race = undefined;
        var select = std.Io.Select(Race).init(self.io, &buf);
        defer select.cancelDiscard(); // `a` is a request arena: a late result cannot leak
        try select.concurrent(.fetched, fetch, .{ self, req, a });
        try select.concurrent(.timer, std.Io.sleep, .{ self.io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake });
        return switch (try select.await()) {
            .fetched => |r| r,
            .timer => error.Timeout,
        };
    }

    fn fetch(self: *Transport, req: HttpClient.Request, a: std.mem.Allocator) anyerror!Fetched {
        var extra: std.ArrayList(std.http.Header) = .empty;
        var std_headers: std.http.Client.Request.Headers = .{ .accept_encoding = .{ .override = "identity" } };
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                std_headers.authorization = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                std_headers.content_type = .{ .override = h.value };
            } else try extra.append(a, .{ .name = h.name, .value = h.value });
        }
        var r = try self.client.request(if (req.method == .POST) .POST else .GET, try std.Uri.parse(req.url), .{
            .headers = std_headers,
            .extra_headers = extra.items,
            .redirect_behavior = .unhandled,
        });
        defer r.deinit();
        if (req.body) |body| {
            r.transfer_encoding = .{ .content_length = body.len };
            var bw = try r.sendBodyUnflushed(&.{});
            try bw.writer.writeAll(body);
            try bw.end();
            try r.connection.?.flush();
        } else try r.sendBodiless();

        var resp = try r.receiveHead(&.{});
        var headers: std.ArrayList(HttpClient.Header) = .empty;
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| try headers.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
        const status: u16 = @backingInt(resp.head.status);
        const expected = resp.head.content_length;
        var out: std.Io.Writer.Allocating = .init(a);
        var transfer: [4096]u8 = undefined;
        _ = try resp.reader(&transfer).streamRemaining(&out.writer);
        const body = out.written();
        if (expected) |n| if (n != body.len) return error.TruncatedBody;
        return .{ .status = status, .headers = headers.items, .body = body };
    }

    fn streaming(_: *anyopaque, _: HttpClient.Request, _: std.mem.Allocator, cb: HttpClient.StreamCallbacks) void {
        cb.on_error(cb.ctx, .{ .kind = .unknown, .message = "streaming is not part of this experiment" });
    }
};

/// Outcome of one HTTP exchange. `lost` means that no response arrived, so the
/// caller cannot know whether the server acted on the request.
pub const Reply = union(enum) {
    http: struct { status: u16, body: []const u8, retry_after_ms: ?u64, date: ?[]const u8 },
    lost: []const u8,
};

pub fn exchange(http: HttpClient, a: std.mem.Allocator, req: HttpClient.Request) Reply {
    const Ctx = struct {
        a: std.mem.Allocator,
        reply: Reply = .{ .lost = "no callback" },
        fn ok(p: ?*anyopaque, r: HttpClient.Response) void {
            const self: *@This() = @ptrCast(@alignCast(p.?));
            const retry = if (r.getHeader("retry-after")) |v| std.fmt.parseInt(u64, v, 10) catch null else null;
            self.reply = .{ .http = .{
                .status = r.status_code,
                .body = self.a.dupe(u8, r.body) catch return,
                .retry_after_ms = if (retry) |s| s * 1000 else null,
                .date = if (r.getHeader("date")) |d| self.a.dupe(u8, d) catch null else null,
            } };
        }
        fn fail(p: ?*anyopaque, e: HttpClient.HttpError) void {
            const self: *@This() = @ptrCast(@alignCast(p.?));
            self.reply = .{ .lost = e.message };
        }
    };
    var ctx: Ctx = .{ .a = a };
    http.request(req, a, Ctx.ok, Ctx.fail, &ctx);
    return ctx.reply;
}
