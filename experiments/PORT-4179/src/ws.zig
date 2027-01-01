//! Minimal RFC 6455 client on top of std.http.Client, so ws and wss share the
//! SDK's existing connection, proxy and certificate handling.
const std = @import("std");
const Io = std.Io;
const Opcode = std.http.Server.WebSocket.Opcode;

pub const max_message = 16 * 1024 * 1024;

pub const Socket = struct {
    io: Io,
    req: std.http.Client.Request,
    write_lock: Io.Mutex = .init,

    /// `url` uses http or https. The caller owns the socket and must `close` it
    /// with the same `gpa`.
    pub fn open(gpa: std.mem.Allocator, client: *std.http.Client, url: []const u8, extra: []const std.http.Header) !*Socket {
        const self = try gpa.create(Socket);
        errdefer gpa.destroy(self);
        var nonce: [16]u8 = undefined;
        client.io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);

        var headers: [16]std.http.Header = undefined;
        if (extra.len + 3 > headers.len) return error.TooManyHeaders;
        headers[0] = .{ .name = "Upgrade", .value = "websocket" };
        headers[1] = .{ .name = "Sec-WebSocket-Version", .value = "13" };
        headers[2] = .{ .name = "Sec-WebSocket-Key", .value = &key };
        @memcpy(headers[3..][0..extra.len], extra);

        self.* = .{ .io = client.io, .req = try client.request(.GET, try std.Uri.parse(url), .{
            .headers = .{ .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .extra_headers = headers[0 .. extra.len + 3],
            .redirect_behavior = .unhandled,
        }) };
        errdefer self.release();
        try self.req.sendBodiless();
        const res = try self.req.receiveHead(&.{});
        if (res.head.status != .switching_protocols) return error.UpgradeRefused;
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept")) {
                if (!std.mem.eql(u8, h.value, &acceptKey(&key))) return error.BadAcceptKey;
                return self;
            }
        }
        return error.BadAcceptKey;
    }

    fn release(self: *Socket) void {
        // The connection no longer speaks HTTP and must not return to the pool.
        self.req.connection.?.closing = true;
        self.req.reader.state = .closing;
        self.req.deinit();
    }

    pub fn close(self: *Socket, gpa: std.mem.Allocator) void {
        self.release();
        gpa.destroy(self);
    }

    pub fn sendText(self: *Socket, text: []const u8) !void {
        return self.send(.text, text);
    }

    fn send(self: *Socket, op: Opcode, data: []const u8) !void {
        self.write_lock.lockUncancelable(self.io);
        defer self.write_lock.unlock(self.io);
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        const conn = self.req.connection.?;
        try writeFrame(conn.writer(), op, data, mask);
        try conn.flush();
    }

    /// Returns the next data message in `buf`, or null once the server closed
    /// the socket cleanly. Answers pings.
    pub fn receive(self: *Socket, gpa: std.mem.Allocator, buf: *std.ArrayList(u8)) !?[]const u8 {
        buf.clearRetainingCapacity();
        const r = self.req.connection.?.reader();
        var started = false;
        while (true) {
            var control: [125]u8 = undefined;
            const h = try readHeader(r);
            switch (h.op) {
                .text, .binary, .continuation => {
                    if ((h.op == .continuation) != started) return error.BadFrame;
                    started = true;
                    if (h.len > max_message - buf.items.len) return error.MessageTooLarge;
                    try r.readSliceAll(try buf.addManyAsSlice(gpa, @intCast(h.len)));
                    if (h.fin) return buf.items;
                },
                .ping, .pong, .connection_close => {
                    if (h.len > control.len or !h.fin) return error.BadFrame;
                    const data = control[0..@intCast(h.len)];
                    try r.readSliceAll(data);
                    switch (h.op) {
                        .ping => try self.send(.pong, data),
                        .connection_close => {
                            self.send(.connection_close, data) catch {};
                            const code = if (data.len >= 2) std.mem.readInt(u16, data[0..2], .big) else 1005;
                            return if (code == 1000 or code == 1005) null else error.ServerClosed;
                        },
                        else => {},
                    }
                },
                else => return error.BadFrame,
            }
        }
    }
};

fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

const Header = struct { op: Opcode, fin: bool, len: u64 };

fn readHeader(r: *Io.Reader) !Header {
    const b0 = try r.takeByte();
    const b1 = try r.takeByte();
    // Reserved bits need an extension; server frames are never masked.
    if (b0 & 0x70 != 0 or b1 & 0x80 != 0) return error.BadFrame;
    const len: u64 = switch (b1 & 0x7f) {
        126 => try r.takeInt(u16, .big),
        127 => try r.takeInt(u64, .big),
        else => |n| n,
    };
    return .{ .op = @fromBackingInt(@intCast(b0 & 0x0f)), .fin = b0 & 0x80 != 0, .len = len };
}

fn writeFrame(w: *Io.Writer, op: Opcode, data: []const u8, mask: [4]u8) !void {
    try w.writeByte(0x80 | @as(u8, @backingInt(op)));
    if (data.len < 126) {
        try w.writeByte(0x80 | @as(u8, @intCast(data.len)));
    } else if (data.len <= std.math.maxInt(u16)) {
        try w.writeByte(0x80 | 126);
        try w.writeInt(u16, @intCast(data.len), .big);
    } else {
        try w.writeByte(0x80 | 127);
        try w.writeInt(u64, data.len, .big);
    }
    try w.writeAll(&mask);
    for (data, 0..) |c, i| try w.writeByte(c ^ mask[i % 4]);
}

test "RFC 6455 accept key and masked frame examples" {
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
    var buf: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeFrame(&w, .text, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, w.buffered());
}

test "frame headers: extended length accepted, masked and reserved refused" {
    var ok: Io.Reader = .fixed(&.{ 0x82, 126, 0x01, 0x00 });
    const h = try readHeader(&ok);
    try std.testing.expectEqual(256, h.len);
    try std.testing.expectEqual(Opcode.binary, h.op);
    var masked: Io.Reader = .fixed(&.{ 0x81, 0x85 });
    try std.testing.expectError(error.BadFrame, readHeader(&masked));
    var reserved: Io.Reader = .fixed(&.{ 0xc1, 0x05 });
    try std.testing.expectError(error.BadFrame, readHeader(&reserved));
}
