const std = @import("std");

/// Minimal RFC 6455 client framing over any reader/writer pair.
pub const Opcode = enum(u4) { continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

pub const Message = struct { opcode: Opcode, data: []const u8 };

pub const ReadError = error{ ReadFailed, EndOfStream, ProtocolError, MessageTooLarge, OutOfMemory };

/// Write one masked, unfragmented client frame. Does not flush.
pub fn writeFrame(w: *std.Io.Writer, opcode: Opcode, payload: []const u8, mask: [4]u8) std.Io.Writer.Error!void {
    try w.writeByte(0x80 | @as(u8, @backingInt(opcode)));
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
    var chunk: [512]u8 = undefined;
    var i: usize = 0;
    while (i < payload.len) {
        const n = @min(chunk.len, payload.len - i);
        for (chunk[0..n], payload[i..][0..n], i..) |*o, p, k| o.* = p ^ mask[k & 3];
        try w.writeAll(chunk[0..n]);
        i += n;
    }
}

/// Reads whole messages, reassembling fragments and letting control frames
/// through between them. Returned data is valid until the next call.
pub const MessageReader = struct {
    in: *std.Io.Reader,
    allocator: std.mem.Allocator,
    max_size: usize = 8 * 1024 * 1024,
    buf: std.ArrayList(u8) = .empty,
    partial: ?Opcode = null,
    delivered: bool = false,
    control: [125]u8 = undefined,

    pub fn deinit(self: *MessageReader) void {
        self.buf.deinit(self.allocator);
    }

    pub fn next(self: *MessageReader) ReadError!Message {
        if (self.delivered) {
            self.buf.clearRetainingCapacity();
            self.delivered = false;
        }
        while (true) {
            const h = (try self.in.takeArray(2)).*;
            const fin = h[0] & 0x80 != 0;
            const op: Opcode = @fromBackingInt(@as(u4, @truncate(h[0])));
            // Reserved bits need an extension we never offer; servers never mask.
            if (h[0] & 0x70 != 0 or h[1] & 0x80 != 0) return error.ProtocolError;
            const len: u64 = switch (h[1]) {
                126 => try self.in.takeInt(u16, .big),
                127 => try self.in.takeInt(u64, .big),
                else => h[1],
            };
            switch (op) {
                .close, .ping, .pong => {
                    if (!fin or len > self.control.len) return error.ProtocolError;
                    const body = self.control[0..@intCast(len)];
                    try self.in.readSliceAll(body);
                    return .{ .opcode = op, .data = body };
                },
                .text, .binary => {
                    if (self.partial != null) return error.ProtocolError;
                    self.partial = op;
                },
                .continuation => if (self.partial == null) return error.ProtocolError,
                _ => return error.ProtocolError,
            }
            if (len > self.max_size - self.buf.items.len) return error.MessageTooLarge;
            const dest = try self.buf.addManyAsSlice(self.allocator, @intCast(len));
            try self.in.readSliceAll(dest);
            if (!fin) continue;
            const kind = self.partial.?;
            self.partial = null;
            self.delivered = true;
            return .{ .opcode = kind, .data = self.buf.items };
        }
    }
};

/// Expected Sec-WebSocket-Accept for a handshake key (std SHA-1, RFC 6455 4.2.2).
pub fn acceptFor(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}
