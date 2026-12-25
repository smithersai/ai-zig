//! Client side of the RFC 6455 frame layer over `std.Io` readers and writers.
//! std ships only the server side (`std.http.Server.WebSocket`), which rejects
//! fragmented messages and requires masked input, so it cannot read a server.

const std = @import("std");

pub const Opcode = enum(u4) { continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

/// Writes one masked, unfragmented frame. Does not flush.
pub fn writeFrame(w: *std.Io.Writer, op: Opcode, payload: []const u8, mask: [4]u8) std.Io.Writer.Error!void {
    try w.writeByte(0x80 | @as(u8, @backingInt(op)));
    if (payload.len < 126) {
        try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xffff) {
        try w.writeByte(0x80 | 126);
        try w.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try w.writeByte(0x80 | 127);
        try w.writeInt(u64, payload.len, .big);
    }
    try w.writeAll(&mask);
    var scratch: [1024]u8 = undefined;
    var off: usize = 0;
    while (off < payload.len) {
        const n = @min(scratch.len, payload.len - off);
        for (scratch[0..n], payload[off..][0..n], off..) |*d, s, i| d.* = s ^ mask[i & 3];
        try w.writeAll(scratch[0..n]);
        off += n;
    }
}

pub const Message = struct { op: Opcode, data: []const u8 };

/// Reassembles messages. Control frames are returned as they arrive, even
/// between the fragments of a data message.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    control: [125]u8 = undefined,
    fragment_op: ?Opcode = null,
    max_message: usize = 4 << 20,

    pub const Error = error{ ProtocolError, MessageTooLarge, OutOfMemory } || std.Io.Reader.Error;

    pub fn deinit(d: *Decoder) void {
        d.buf.deinit(d.gpa);
    }

    /// The returned data is valid until the next call.
    pub fn next(d: *Decoder, r: *std.Io.Reader) Error!Message {
        while (true) {
            const h0 = try r.takeByte();
            const h1 = try r.takeByte();
            const fin = h0 & 0x80 != 0;
            const op: Opcode = @fromBackingInt(@as(u4, @truncate(h0)));
            // No extension was negotiated, and servers never mask.
            if (h0 & 0x70 != 0 or h1 & 0x80 != 0) return error.ProtocolError;
            const len: u64 = switch (h1 & 0x7f) {
                126 => try r.takeInt(u16, .big),
                127 => try r.takeInt(u64, .big),
                else => |n| n,
            };
            switch (op) {
                .close, .ping, .pong => {
                    if (!fin or len > 125) return error.ProtocolError;
                    const out = d.control[0..@intCast(len)];
                    try r.readSliceAll(out);
                    return .{ .op = op, .data = out };
                },
                .text, .binary => {
                    if (d.fragment_op != null) return error.ProtocolError;
                    d.buf.clearRetainingCapacity();
                    d.fragment_op = op;
                },
                .continuation => if (d.fragment_op == null) return error.ProtocolError,
                _ => return error.ProtocolError,
            }
            if (len > d.max_message - d.buf.items.len) return error.MessageTooLarge;
            try r.readSliceAll(try d.buf.addManyAsSlice(d.gpa, @intCast(len)));
            if (fin) {
                const whole = d.fragment_op.?;
                d.fragment_op = null;
                return .{ .op = whole, .data = d.buf.items };
            }
        }
    }
};

/// `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key`.
pub fn acceptKey(key: []const u8) [28]u8 {
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &h.finalResult());
    return out;
}

const testing = std.testing;

test "accept key matches the RFC 6455 section 1.3 example" {
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "masked frame matches the RFC 6455 section 5.7 example" {
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFrame(&w, .text, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, w.buffered());
}

test "frame length encodings at every boundary" {
    for ([_]usize{ 0, 125, 126, 0xffff, 0x10000 }) |n| {
        const payload = try testing.allocator.alloc(u8, n);
        defer testing.allocator.free(payload);
        for (payload, 0..) |*p, i| p.* = @truncate(i *% 31);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeFrame(&out.writer, .binary, payload, .{ 1, 2, 3, 4 });
        const f = out.written();
        const head: usize = if (n < 126) 2 else if (n <= 0xffff) 4 else 10;
        try testing.expectEqual(head + 4 + n, f.len);
        for (f[head + 4 ..], payload, 0..) |got, want, i| try testing.expectEqual(want, got ^ f[head + (i & 3)]);
    }
}

test "fragments reassemble around an interleaved ping" {
    var r: std.Io.Reader = .fixed(&[_]u8{ 0x01, 0x03, 'H', 'e', 'l', 0x89, 0x01, '!', 0x80, 0x02, 'l', 'o' });
    var d: Decoder = .{ .gpa = testing.allocator };
    defer d.deinit();
    const ping = try d.next(&r);
    try testing.expectEqual(Opcode.ping, ping.op);
    try testing.expectEqualStrings("!", ping.data);
    const msg = try d.next(&r);
    try testing.expectEqual(Opcode.text, msg.op);
    try testing.expectEqualStrings("Hello", msg.data);
    try testing.expectError(error.EndOfStream, d.next(&r));
}

test "malformed frames are rejected" {
    const cases = [_][]const u8{
        &.{ 0x81, 0x81, 0, 0, 0, 0, 'x' }, // masked by the server
        &.{ 0xc1, 0x00 }, // reserved bit
        &.{ 0x80, 0x00 }, // continuation of nothing
        &.{ 0x09, 0x00 }, // fragmented ping
        &.{ 0x89, 126, 0, 126 }, // oversized ping
        &.{ 0x83, 0x00 }, // unknown opcode
        &.{ 0x01, 0x00, 0x81, 0x00 }, // new message inside a fragmented one
    };
    for (cases) |bytes| {
        var r: std.Io.Reader = .fixed(bytes);
        var d: Decoder = .{ .gpa = testing.allocator };
        defer d.deinit();
        try testing.expectError(error.ProtocolError, d.next(&r));
    }
    var r: std.Io.Reader = .fixed(&[_]u8{ 0x81, 127, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff });
    var d: Decoder = .{ .gpa = testing.allocator };
    defer d.deinit();
    try testing.expectError(error.MessageTooLarge, d.next(&r));
}
