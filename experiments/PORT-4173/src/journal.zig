const std = @import("std");

/// Bounded ring of audio bytes addressed by absolute capture offset.
/// Bytes stay until the server acknowledges them, so a reconnect can replay
/// exactly the audio the server never confirmed. Not thread-safe.
pub const Journal = struct {
    buf: []u8,
    /// Oldest retained offset (everything before it was acknowledged).
    base: u64 = 0,
    /// Offset one past the newest captured byte.
    head: u64 = 0,

    /// Caller owns the journal and must call `deinit` with the same allocator.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) !Journal {
        std.debug.assert(capacity > 0);
        return .{ .buf = try allocator.alloc(u8, capacity) };
    }

    pub fn deinit(self: *Journal, allocator: std.mem.Allocator) void {
        allocator.free(self.buf);
        self.* = undefined;
    }

    pub fn len(self: *const Journal) usize {
        return @intCast(self.head - self.base);
    }

    /// All-or-nothing: on `JournalFull` no byte is stored, so the caller knows
    /// precisely which audio was refused.
    pub fn push(self: *Journal, bytes: []const u8) error{JournalFull}!void {
        if (bytes.len > self.buf.len - self.len()) return error.JournalFull;
        const at: usize = @intCast(self.head % self.buf.len);
        const first = @min(bytes.len, self.buf.len - at);
        @memcpy(self.buf[at..][0..first], bytes[0..first]);
        @memcpy(self.buf[0 .. bytes.len - first], bytes[first..]);
        self.head += bytes.len;
    }

    /// Copy retained bytes starting at `offset`; returns the filled prefix.
    pub fn read(self: *const Journal, offset: u64, out: []u8) []u8 {
        std.debug.assert(offset >= self.base and offset <= self.head);
        const n: usize = @intCast(@min(out.len, self.head - offset));
        const at: usize = @intCast(offset % self.buf.len);
        const first = @min(n, self.buf.len - at);
        @memcpy(out[0..first], self.buf[at..][0..first]);
        @memcpy(out[first..n], self.buf[0 .. n - first]);
        return out[0..n];
    }

    /// Forget bytes before `offset`. Offsets outside the window are clamped.
    pub fn trim(self: *Journal, offset: u64) void {
        self.base = std.math.clamp(offset, self.base, self.head);
    }
};
