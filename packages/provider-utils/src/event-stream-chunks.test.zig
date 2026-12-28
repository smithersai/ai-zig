const std = @import("std");
const EventSourceParser = @import("parse-json-event-stream.zig").EventSourceParser;
const Event = EventSourceParser.Event;

/// Mixes LF, CR and CRLF, and ends with an event that is never dispatched.
const stream = "\xEF\xBB\xBF: open\n" ++
    "event: replaced\revent: delta\r\ndata: {\"a\": 1}\ndata\rdata:  b:c\r\n\r\n" ++
    "event: no-data\n\n" ++
    "data:\r\r" ++
    "event: done\ndata: [DONE]\n\n" ++
    "id: 7\nretry: 10\nDATA: no\ndatabase: no\ndata: \u{1F331}\r\n\n" ++
    "event: tail\rdata: [DONE]\r: note\rdata: x\r\n\r\n" ++
    "event: open\ndata: pending\n";

const stream_events = [_]Event{
    .{ .event_type = "delta", .data = "{\"a\": 1}\n\n b:c" },
    .{ .event_type = null, .data = "" },
    .{ .event_type = null, .data = "\u{1F331}" },
    .{ .event_type = "tail", .data = "[DONE]\nx" },
};

const EventLog = struct {
    text: std.ArrayList(u8) = .empty,

    fn deinit(self: *EventLog) void {
        self.text.deinit(std.testing.allocator);
    }

    fn record(ctx: ?*anyopaque, event: Event) void {
        const self: *EventLog = @ptrCast(@alignCast(ctx.?));
        self.text.print(std.testing.allocator, "[{?s}|{s}]\n", .{ event.event_type, event.data }) catch @panic("OOM in test");
    }

    fn expect(self: *const EventLog, events: []const Event) !void {
        var expected: EventLog = .{};
        defer expected.deinit();
        for (events) |event| record(&expected, event);
        try std.testing.expectEqualStrings(expected.text.items, self.text.items);
    }
};

test "event stream chunks: every byte split yields the known events" {
    for (0..stream.len + 1) |split| {
        errdefer std.debug.print("failing split: {d}\n", .{split});
        var parser = EventSourceParser.init(std.testing.allocator);
        defer parser.deinit();
        var log: EventLog = .{};
        defer log.deinit();
        for ([_][]const u8{ stream[0..split], "", stream[split..] }) |chunk| {
            try parser.feed(chunk, EventLog.record, &log);
        }
        try log.expect(&stream_events);
    }
}

test "event stream chunks: seeded fragments with empty chunks yield the known events" {
    for (0..256) |seed| {
        errdefer std.debug.print("failing seed: {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var parser = EventSourceParser.init(std.testing.allocator);
        defer parser.deinit();
        var log: EventLog = .{};
        defer log.deinit();
        var offset: usize = 0;
        while (offset < stream.len) {
            const len = random.uintAtMost(usize, @min(9, stream.len - offset));
            try parser.feed(stream[offset..][0..len], EventLog.record, &log);
            offset += len;
        }
        try log.expect(&stream_events);
    }
}

test "event stream chunks: empty chunks keep a split CRLF whole and CR dispatches at once" {
    var parser = EventSourceParser.init(std.testing.allocator);
    defer parser.deinit();
    var log: EventLog = .{};
    defer log.deinit();
    const events = [_]Event{
        .{ .event_type = null, .data = "a\nb" },
        .{ .event_type = null, .data = "c" },
    };
    const steps = [_]struct { chunk: []const u8, dispatched: usize }{
        .{ .chunk = "data: a\r", .dispatched = 0 },
        .{ .chunk = "", .dispatched = 0 },
        .{ .chunk = "\n", .dispatched = 0 },
        .{ .chunk = "data: b\r\n", .dispatched = 0 },
        .{ .chunk = "\r", .dispatched = 1 },
        .{ .chunk = "", .dispatched = 1 },
        .{ .chunk = "\n", .dispatched = 1 },
        .{ .chunk = "data: c\n", .dispatched = 1 },
        .{ .chunk = "\n", .dispatched = 2 },
    };
    for (steps, 0..) |step, index| {
        errdefer std.debug.print("failing step: {d}\n", .{index});
        try parser.feed(step.chunk, EventLog.record, &log);
        try log.expect(events[0..step.dispatched]);
    }
}

test "event stream chunks: reset at every byte offset starts a fresh stream" {
    for (0..stream.len + 1) |cut| {
        errdefer std.debug.print("failing reset offset: {d}\n", .{cut});
        var parser = EventSourceParser.init(std.testing.allocator);
        defer parser.deinit();
        var log: EventLog = .{};
        defer log.deinit();
        try parser.feed(stream[0..cut], EventLog.record, &log);
        parser.reset();
        log.text.clearRetainingCapacity();
        // The mark is only stripped at the start, and the missing type exposes a stale one.
        try parser.feed("\xEF\xBB\xBFdata: fresh\n\n", EventLog.record, &log);
        try log.expect(&.{.{ .event_type = null, .data = "fresh" }});
    }
}
