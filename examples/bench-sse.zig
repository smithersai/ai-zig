const std = @import("std");
const Parser = @import("provider-utils").EventSourceParser;

const Check = struct {
    expected: []const u8,
    count: usize = 0,
    valid: bool = true,

    fn onEvent(ctx: ?*anyopaque, event: Parser.Event) void {
        const self: *Check = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, event.event_type orelse "", "delta") or
            !std.mem.eql(u8, event.data, self.expected)) self.valid = false;
        self.count += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    var text: [8192]u8 = undefined;
    @memset(&text, 'x');
    const payload = try std.fmt.allocPrint(init.gpa, "{{\"delta\":\"{s}\"}}", .{&text});
    defer init.gpa.free(payload);
    const frame = try std.fmt.allocPrint(init.gpa, "event: delta\r\ndata: {s}\r\n\r\ndata: [DONE]\r\n\r\n", .{payload});
    defer init.gpa.free(frame);

    const events = 32;
    for ([_]usize{ 64, 4096, frame.len }) |chunk| {
        var parser = Parser.init(init.gpa);
        defer parser.deinit();
        var samples: [9]u64 = undefined;
        for (0..samples.len + 1) |i| {
            parser.reset();
            var check = Check{ .expected = payload };
            const start = std.Io.Clock.awake.now(init.io);
            for (0..events) |_| {
                var offset: usize = 0;
                while (offset < frame.len) : (offset += chunk) {
                    try parser.feed(frame[offset..@min(offset + chunk, frame.len)], Check.onEvent, &check);
                }
            }
            const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io));
            if (!check.valid or check.count != events) return error.UnexpectedStream;
            if (i != 0) samples[i - 1] = @intCast(elapsed.nanoseconds);
        }
        std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
        const capacity = parser.buffer.capacity + parser.data_buffer.capacity;
        std.debug.print("events={d} chunk={d} buffer_bytes={d} median_ns={d} samples_ns={any}\n", .{
            events, chunk, capacity, samples[samples.len / 2], samples,
        });
    }
}
