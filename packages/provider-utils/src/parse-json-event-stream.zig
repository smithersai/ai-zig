const std = @import("std");
const json_value = @import("provider").json_value;
const parse_json = @import("parse-json.zig");

/// Server-Sent Events (SSE) parser for JSON event streams.
/// Parses text/event-stream format and extracts JSON data payloads.
pub const EventSourceParser = struct {
    buffer: std.ArrayList(u8),
    /// Prefix of the buffered partial line already checked for CR and LF.
    scanned: usize = 0,
    data_buffer: std.ArrayList(u8),
    event_type: ?[]const u8,
    has_data_field: bool,
    /// The last chunk ended in CR, so a leading LF in the next one belongs to it
    skip_next_lf: bool,
    /// No line has been read yet, so a byte order mark may still follow
    at_start: bool,
    allocator: std.mem.Allocator,
    /// Maximum buffer size in bytes. null = no limit.
    max_buffer_size: ?usize,

    const Self = @This();

    /// Initialize a new event source parser with no buffer limit
    pub fn init(allocator: std.mem.Allocator) Self {
        return initWithMaxBuffer(allocator, null);
    }

    /// Initialize a new event source parser with a maximum buffer size
    pub fn initWithMaxBuffer(allocator: std.mem.Allocator, max_buffer_size: ?usize) Self {
        return .{
            .buffer = std.ArrayList(u8).empty,
            .data_buffer = std.ArrayList(u8).empty,
            .event_type = null,
            .has_data_field = false,
            .skip_next_lf = false,
            .at_start = true,
            .allocator = allocator,
            .max_buffer_size = max_buffer_size,
        };
    }

    /// Deinitialize the parser
    pub fn deinit(self: *Self) void {
        self.buffer.deinit(self.allocator);
        self.data_buffer.deinit(self.allocator);
        if (self.event_type) |et| {
            self.allocator.free(et);
        }
    }

    /// Reset the parser state for reuse
    pub fn reset(self: *Self) void {
        self.buffer.clearRetainingCapacity();
        self.scanned = 0;
        self.data_buffer.clearRetainingCapacity();
        self.has_data_field = false;
        self.skip_next_lf = false;
        self.at_start = true;
        if (self.event_type) |et| {
            self.allocator.free(et);
            self.event_type = null;
        }
    }

    /// Event parsed from the stream
    pub const Event = struct {
        event_type: ?[]const u8,
        data: []const u8,
    };

    /// Feed data to the parser and emit events via callback
    pub fn feed(
        self: *Self,
        data: []const u8,
        on_event: *const fn (ctx: ?*anyopaque, event: Event) void,
        ctx: ?*anyopaque,
    ) !void {
        var input = data;
        // A CRLF can be split across chunks. The CR already ended the line, so
        // its LF must not count as a second, empty line.
        if (self.skip_next_lf and input.len > 0) {
            self.skip_next_lf = false;
            if (input[0] == '\n') input = input[1..];
        }

        // Parsed fields stay buffered until a blank line dispatches the event.
        if (self.max_buffer_size) |max_size| {
            const type_len = if (self.event_type) |name| name.len else 0;
            const available = max_size -| self.buffer.items.len -| self.data_buffer.items.len -| type_len;
            if (input.len > available) return error.BufferLimitExceeded;
        }
        try self.buffer.appendSlice(self.allocator, input);

        // Process complete lines, then remove them from the buffer in one move
        var consumed: usize = 0;
        defer {
            if (consumed != 0) {
                const rest = self.buffer.items[consumed..];
                std.mem.copyForwards(u8, self.buffer.items[0..rest.len], rest);
                self.buffer.shrinkRetainingCapacity(rest.len);
            }
        }
        // Keep the full line for processLine, but search only the new bytes.
        // If processing fails, the retained tail may still contain complete lines.
        var search_from = self.scanned;
        self.scanned = 0;
        while (self.findLineEnd(search_from)) |line_end| {
            const line = self.buffer.items[consumed..line_end.end];
            consumed = line_end.next;
            search_from = consumed;
            try self.processLine(line, on_event, ctx);
        }
        self.scanned = self.buffer.items.len - consumed;
    }

    const LineEnd = struct {
        end: usize,
        /// Start of the following line
        next: usize,
    };

    fn findLineEnd(self: *Self, from: usize) ?LineEnd {
        const items = self.buffer.items;
        const end = std.mem.indexOfAnyPos(u8, items, from, "\r\n") orelse return null;
        if (items[end] == '\n') return .{ .end = end, .next = end + 1 };
        if (end + 1 == items.len) {
            self.skip_next_lf = true;
            return .{ .end = end, .next = end + 1 };
        }
        return .{ .end = end, .next = if (items[end + 1] == '\n') end + 2 else end + 1 };
    }

    fn processLine(
        self: *Self,
        raw_line: []const u8,
        on_event: *const fn (ctx: ?*anyopaque, event: Event) void,
        ctx: ?*anyopaque,
    ) !void {
        var line = raw_line;
        if (self.at_start) {
            self.at_start = false;
            const byte_order_mark = "\xEF\xBB\xBF";
            if (std.mem.startsWith(u8, line, byte_order_mark)) line = line[byte_order_mark.len..];
        }

        // Empty line = dispatch event
        if (line.len == 0) {
            // Skip [DONE] events (OpenAI convention)
            if (self.has_data_field and !std.mem.eql(u8, self.data_buffer.items, "[DONE]")) {
                on_event(ctx, .{
                    .event_type = self.event_type,
                    .data = self.data_buffer.items,
                });
            }
            // An event without data is dropped, and its type must not leak into the next one
            self.data_buffer.clearRetainingCapacity();
            self.has_data_field = false;
            if (self.event_type) |et| {
                self.allocator.free(et);
                self.event_type = null;
            }
            return;
        }

        // Skip comments
        if (line[0] == ':') {
            return;
        }

        // Parse field:value. A line without a colon is a field with an empty value
        const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse line.len;
        const field = line[0..colon_idx];
        var value = if (colon_idx < line.len) line[colon_idx + 1 ..] else "";

        // Skip leading space after colon
        if (value.len > 0 and value[0] == ' ') {
            value = value[1..];
        }

        if (std.mem.eql(u8, field, "event")) {
            const event_type = try self.allocator.dupe(u8, value);
            if (self.event_type) |et| {
                self.allocator.free(et);
            }
            self.event_type = event_type;
        } else if (std.mem.eql(u8, field, "data")) {
            if (self.has_data_field) {
                try self.data_buffer.append(self.allocator, '\n');
            }
            self.has_data_field = true;
            try self.data_buffer.appendSlice(self.allocator, value);
        }
        // Ignore 'id' and 'retry' fields for now
    }
};

/// Parse a JSON event stream, calling the callback for each parsed JSON event.
pub fn parseJsonEventStream(
    comptime T: type,
    allocator: std.mem.Allocator,
    on_event: *const fn (ctx: ?*anyopaque, result: ParseEventResult(T)) void,
    ctx: ?*anyopaque,
) JsonEventStreamParser(T) {
    return JsonEventStreamParser(T).init(allocator, on_event, ctx);
}

/// Result of parsing a JSON event
pub fn ParseEventResult(comptime T: type) type {
    return union(enum) {
        success: struct {
            value: T,
            raw: []const u8,
        },
        failure: struct {
            message: []const u8,
            raw: []const u8,
        },
    };
}

/// JSON event stream parser that parses SSE events and extracts JSON data
pub fn JsonEventStreamParser(comptime T: type) type {
    return struct {
        sse_parser: EventSourceParser,
        on_event: *const fn (ctx: ?*anyopaque, result: ParseEventResult(T)) void,
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,

        const Self = @This();

        pub fn init(
            allocator: std.mem.Allocator,
            on_event: *const fn (ctx: ?*anyopaque, result: ParseEventResult(T)) void,
            ctx: ?*anyopaque,
        ) Self {
            return .{
                .sse_parser = EventSourceParser.init(allocator),
                .on_event = on_event,
                .ctx = ctx,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.sse_parser.deinit();
        }

        /// Feed data to the parser
        pub fn feed(self: *Self, data: []const u8) !void {
            try self.sse_parser.feed(data, handleEvent, self);
        }

        fn handleEvent(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *Self = @ptrCast(@alignCast(ctx));

            // Parse the JSON data. The value only lives until the callback returns
            const parsed = std.json.parseFromSlice(T, self.allocator, event.data, .{
                .ignore_unknown_fields = true,
            }) catch |err| {
                self.on_event(self.ctx, .{
                    .failure = .{
                        .message = @errorName(err),
                        .raw = event.data,
                    },
                });
                return;
            };
            defer parsed.deinit();
            self.on_event(self.ctx, .{
                .success = .{
                    .value = parsed.value,
                    .raw = event.data,
                },
            });
        }
    };
}

/// Streaming callbacks for JSON event streams
pub const JsonEventStreamCallbacks = struct {
    on_event: *const fn (ctx: ?*anyopaque, data: json_value.JsonValue) void,
    on_error: *const fn (ctx: ?*anyopaque, message: []const u8, raw: []const u8) void,
    on_complete: *const fn (ctx: ?*anyopaque) void,
    ctx: ?*anyopaque = null,
};

/// Simple JSON event stream processor that doesn't require type parameter
pub const SimpleJsonEventStreamParser = struct {
    sse_parser: EventSourceParser,
    callbacks: JsonEventStreamCallbacks,
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(
        allocator: std.mem.Allocator,
        callbacks: JsonEventStreamCallbacks,
    ) Self {
        return .{
            .sse_parser = EventSourceParser.init(allocator),
            .callbacks = callbacks,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.sse_parser.deinit();
    }

    pub fn feed(self: *Self, data: []const u8) !void {
        try self.sse_parser.feed(data, handleEvent, self);
    }

    pub fn complete(self: *Self) void {
        self.callbacks.on_complete(self.callbacks.ctx);
    }

    fn handleEvent(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        const parse_result = parse_json.safeParseJson(event.data, self.allocator);

        switch (parse_result) {
            .success => |parsed| {
                self.callbacks.on_event(self.callbacks.ctx, parsed);
            },
            .failure => |err| {
                self.callbacks.on_error(self.callbacks.ctx, err.message, event.data);
            },
        }
    }
};

test "EventSourceParser basic" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var events = std.ArrayList([]const u8).empty;
    defer {
        for (events.items) |e| allocator.free(e);
        events.deinit(allocator);
    }

    const TestContext = struct {
        events: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = self.allocator.dupe(u8, event.data) catch return;
            self.events.append(self.allocator, data) catch {
                self.allocator.free(data);
            };
        }
    };

    var test_ctx = TestContext{
        .events = &events,
        .allocator = allocator,
    };

    try parser.feed("data: {\"text\": \"hello\"}\n\n", TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("{\"text\": \"hello\"}", events.items[0]);
}

test "EventSourceParser ignores DONE" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var event_count: usize = 0;

    try parser.feed("data: [DONE]\n\n", struct {
        fn handler(_: ?*anyopaque, _: EventSourceParser.Event) void {
            // This should not be called for [DONE]
            unreachable;
        }
    }.handler, &event_count);

    try std.testing.expectEqual(@as(usize, 0), event_count);
}

test "EventSourceParser multiple events" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var events = std.ArrayList([]const u8).empty;
    defer {
        for (events.items) |e| allocator.free(e);
        events.deinit(allocator);
    }

    const TestContext = struct {
        events: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = self.allocator.dupe(u8, event.data) catch return;
            self.events.append(self.allocator, data) catch {
                self.allocator.free(data);
            };
        }
    };

    var test_ctx = TestContext{
        .events = &events,
        .allocator = allocator,
    };

    const stream_data =
        \\data: {"id":1}
        \\
        \\data: {"id":2}
        \\
        \\data: {"id":3}
        \\
        \\
    ;

    try parser.feed(stream_data, TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 3), events.items.len);
    try std.testing.expectEqualStrings("{\"id\":1}", events.items[0]);
    try std.testing.expectEqualStrings("{\"id\":2}", events.items[1]);
    try std.testing.expectEqualStrings("{\"id\":3}", events.items[2]);
}

test "EventSourceParser multiline data" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var events = std.ArrayList([]const u8).empty;
    defer {
        for (events.items) |e| allocator.free(e);
        events.deinit(allocator);
    }

    const TestContext = struct {
        events: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = self.allocator.dupe(u8, event.data) catch return;
            self.events.append(self.allocator, data) catch {
                self.allocator.free(data);
            };
        }
    };

    var test_ctx = TestContext{
        .events = &events,
        .allocator = allocator,
    };

    const stream_data =
        \\data: line 1
        \\data: line 2
        \\data: line 3
        \\
        \\
    ;

    try parser.feed(stream_data, TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("line 1\nline 2\nline 3", events.items[0]);
}

test "EventSourceParser with event types" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var event_types = std.ArrayList([]const u8).empty;
    defer {
        for (event_types.items) |e| allocator.free(e);
        event_types.deinit(allocator);
    }

    const TestContext = struct {
        event_types: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (event.event_type) |et| {
                const event_type = self.allocator.dupe(u8, et) catch return;
                self.event_types.append(self.allocator, event_type) catch {
                    self.allocator.free(event_type);
                };
            }
        }
    };

    var test_ctx = TestContext{
        .event_types = &event_types,
        .allocator = allocator,
    };

    const stream_data =
        \\event: message
        \\data: {"text":"hello"}
        \\
        \\event: error
        \\data: {"error":"failed"}
        \\
        \\
    ;

    try parser.feed(stream_data, TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 2), event_types.items.len);
    try std.testing.expectEqualStrings("message", event_types.items[0]);
    try std.testing.expectEqualStrings("error", event_types.items[1]);
}

test "EventSourceParser ignores comments" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var event_count: usize = 0;

    const stream_data =
        \\: this is a comment
        \\data: real data
        \\: another comment
        \\
        \\
    ;

    try parser.feed(stream_data, struct {
        fn handler(ctx: ?*anyopaque, _: EventSourceParser.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    }.handler, &event_count);

    try std.testing.expectEqual(@as(usize, 1), event_count);
}

test "EventSourceParser different line endings" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var events = std.ArrayList([]const u8).empty;
    defer {
        for (events.items) |e| allocator.free(e);
        events.deinit(allocator);
    }

    const TestContext = struct {
        events: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = self.allocator.dupe(u8, event.data) catch return;
            self.events.append(self.allocator, data) catch {
                self.allocator.free(data);
            };
        }
    };

    var test_ctx = TestContext{
        .events = &events,
        .allocator = allocator,
    };

    // Test \r\n (Windows)
    try parser.feed("data: test1\r\n\r\n", TestContext.handler, &test_ctx);

    // Test \n (Unix)
    try parser.feed("data: test2\n\n", TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 2), events.items.len);
}

test "EventSourceParser chunked input" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var events = std.ArrayList([]const u8).empty;
    defer {
        for (events.items) |e| allocator.free(e);
        events.deinit(allocator);
    }

    const TestContext = struct {
        events: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = self.allocator.dupe(u8, event.data) catch return;
            self.events.append(self.allocator, data) catch {
                self.allocator.free(data);
            };
        }
    };

    var test_ctx = TestContext{
        .events = &events,
        .allocator = allocator,
    };

    // Feed data in small chunks
    try parser.feed("data: ", TestContext.handler, &test_ctx);
    try parser.feed("hello", TestContext.handler, &test_ctx);
    try parser.feed(" world", TestContext.handler, &test_ctx);
    try parser.feed("\n", TestContext.handler, &test_ctx);
    try parser.feed("\n", TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("hello world", events.items[0]);
}

test "EventSourceParser resets after a partial line and keeps subsequent split data" {
    var parser = EventSourceParser.init(std.testing.allocator);
    defer parser.deinit();
    const Check = struct {
        fn onEvent(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, event.data, "new")) count.* += 1;
        }
    };
    var count: usize = 0;
    try parser.feed("data: unfinished line", Check.onEvent, &count);
    parser.reset();
    try parser.feed("data: n", Check.onEvent, &count);
    try parser.feed("", Check.onEvent, &count);
    try parser.feed("ew\r", Check.onEvent, &count);
    try parser.feed("\n\r\n", Check.onEvent, &count);
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "EventSourceParser reset" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var event_count: usize = 0;

    try parser.feed("data: test\n\n", struct {
        fn handler(ctx: ?*anyopaque, _: EventSourceParser.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    }.handler, &event_count);

    try std.testing.expectEqual(@as(usize, 1), event_count);

    parser.reset();
    event_count = 0;

    try parser.feed("data: test2\n\n", struct {
        fn handler(ctx: ?*anyopaque, _: EventSourceParser.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    }.handler, &event_count);

    try std.testing.expectEqual(@as(usize, 1), event_count);
}

test "EventSourceParser empty data field" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.init(allocator);
    defer parser.deinit();

    var events = std.ArrayList([]const u8).empty;
    defer {
        for (events.items) |e| allocator.free(e);
        events.deinit(allocator);
    }

    const TestContext = struct {
        events: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn handler(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = self.allocator.dupe(u8, event.data) catch return;
            self.events.append(self.allocator, data) catch {
                self.allocator.free(data);
            };
        }
    };

    var test_ctx = TestContext{
        .events = &events,
        .allocator = allocator,
    };

    try parser.feed("data:\n\n", TestContext.handler, &test_ctx);

    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("", events.items[0]);
}

test "rejects event stream exceeding buffer limit" {
    const allocator = std.testing.allocator;

    var parser = EventSourceParser.initWithMaxBuffer(allocator, 64);
    defer parser.deinit();

    var event_count: usize = 0;

    // Feed data that exceeds the buffer limit (no newline so it accumulates)
    const chunk = "data: " ++ @as([70]u8, @splat('x'));
    const result = parser.feed(chunk, struct {
        fn handler(ctx: ?*anyopaque, _: EventSourceParser.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    }.handler, &event_count);

    try std.testing.expectError(error.BufferLimitExceeded, result);
    try std.testing.expectEqual(@as(usize, 0), event_count);
}

test "SimpleJsonEventStreamParser basic" {
    const allocator = std.testing.allocator;

    var received_events = std.ArrayList(json_value.JsonValue).empty;
    defer {
        for (received_events.items) |*event| {
            event.deinit(allocator);
        }
        received_events.deinit(allocator);
    }

    var error_count: usize = 0;
    var complete_called = false;

    const TestContext = struct {
        events: *std.ArrayList(json_value.JsonValue),
        error_count: *usize,
        complete_called: *bool,
        allocator: std.mem.Allocator,
    };

    var test_ctx = TestContext{
        .events = &received_events,
        .error_count = &error_count,
        .complete_called = &complete_called,
        .allocator = allocator,
    };

    var parser = SimpleJsonEventStreamParser.init(allocator, .{
        .on_event = struct {
            fn handler(ctx: ?*anyopaque, data: json_value.JsonValue) void {
                const self: *TestContext = @ptrCast(@alignCast(ctx));
                self.events.append(self.allocator, data) catch {
                    var mutable_data = data;
                    mutable_data.deinit(self.allocator);
                };
            }
        }.handler,
        .on_error = struct {
            fn handler(ctx: ?*anyopaque, _: []const u8, _: []const u8) void {
                const self: *TestContext = @ptrCast(@alignCast(ctx));
                self.error_count.* += 1;
            }
        }.handler,
        .on_complete = struct {
            fn handler(ctx: ?*anyopaque) void {
                const self: *TestContext = @ptrCast(@alignCast(ctx));
                self.complete_called.* = true;
            }
        }.handler,
        .ctx = &test_ctx,
    });
    defer parser.deinit();

    try parser.feed("data: {\"text\":\"hello\"}\n\n");
    try parser.feed("data: {\"text\":\"world\"}\n\n");
    parser.complete();

    try std.testing.expectEqual(@as(usize, 2), received_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), error_count);
    try std.testing.expect(complete_called);
}

const RecordedEvents = struct {
    text: std.ArrayList(u8) = .empty,

    fn onEvent(ctx: ?*anyopaque, event: EventSourceParser.Event) void {
        const self: *RecordedEvents = @ptrCast(@alignCast(ctx.?));
        self.text.print(std.testing.allocator, "<{s}|{s}>", .{ event.event_type orelse "", event.data }) catch @panic("OOM in test");
    }

    fn expect(expected: []const u8, chunks: []const []const u8) !void {
        var parser = EventSourceParser.init(std.testing.allocator);
        defer parser.deinit();
        var recorded: RecordedEvents = .{};
        defer recorded.text.deinit(std.testing.allocator);
        for (chunks) |chunk| try parser.feed(chunk, onEvent, &recorded);
        try std.testing.expectEqualStrings(expected, recorded.text.items);
    }
};

test "event stream limit counts multiline data, event type and partial lines until dispatch" {
    var parser = EventSourceParser.initWithMaxBuffer(std.testing.allocator, 16);
    defer parser.deinit();
    var recorded: RecordedEvents = .{};
    defer recorded.text.deinit(std.testing.allocator);

    try parser.feed("event:x\n", RecordedEvents.onEvent, &recorded);
    try parser.feed("data:abc\n", RecordedEvents.onEvent, &recorded);
    try parser.feed("data:def\n", RecordedEvents.onEvent, &recorded);
    try parser.feed("data:", RecordedEvents.onEvent, &recorded);
    // One type byte, seven data bytes (including the newline), and five pending bytes.
    try std.testing.expectError(error.BufferLimitExceeded, parser.feed("ghi\n", RecordedEvents.onEvent, &recorded));
    try std.testing.expectEqual(0, recorded.text.items.len);
    try parser.feed("gh\n", RecordedEvents.onEvent, &recorded);
    try parser.feed("\n", RecordedEvents.onEvent, &recorded);
    try parser.feed("data:123456789\n\n", RecordedEvents.onEvent, &recorded);
    try std.testing.expectEqualStrings("<x|abc\ndef\ngh><|123456789>", recorded.text.items);
}

test "EventSourceParser keeps an event whole wherever a CRLF stream is split" {
    const stream = "event: a\r\ndata: 1\r\ndata: 2\r\n\r\ndata: 3\r\n\r\n";
    for (0..stream.len + 1) |split| {
        try RecordedEvents.expect("<a|1\n2><|3>", &.{ stream[0..split], stream[split..] });
    }
}

test "EventSourceParser follows the event stream format for sparse fields" {
    // An event without data does not name the next one
    try RecordedEvents.expect("<|1>", &.{"event: ping\n\ndata: 1\n\n"});
    // Empty data lines count as lines
    try RecordedEvents.expect("<|\n1>", &.{"data\ndata: 1\n\n"});
    // A leading byte order mark is not part of the first field
    try RecordedEvents.expect("<|1>", &.{ "\xEF\xBB", "\xBFdata: 1\n\n" });
}

test "JsonEventStreamParser converts events to the requested type" {
    const Delta = struct { id: u32, text: []const u8 };
    const Seen = struct {
        ids: u32 = 0,
        failures: u32 = 0,

        fn onEvent(ctx: ?*anyopaque, result: ParseEventResult(Delta)) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (result) {
                .success => |s| {
                    std.testing.expectEqualStrings("hi", s.value.text) catch @panic("wrong text");
                    self.ids += s.value.id;
                },
                .failure => self.failures += 1,
            }
        }
    };
    var seen: Seen = .{};
    var parser = parseJsonEventStream(Delta, std.testing.allocator, Seen.onEvent, &seen);
    defer parser.deinit();
    try parser.feed("data: {\"id\":7,\"text\":\"hi\",\"new\":1}\n\ndata: {\"id\":\n\n");
    try std.testing.expectEqual(7, seen.ids);
    try std.testing.expectEqual(1, seen.failures);
}

test "EventSourceParser preserves multiline Unicode events for every fixed chunk size" {
    const stream = "\xEF\xBB\xBFevent: name\r\ndata: café\r\ndata: 🌱\r\n\r\n: keep-alive\r\ndata: ok\r\n\r\n";
    for (1..stream.len + 1) |width| {
        var chunks: [stream.len][]const u8 = undefined;
        var count: usize = 0;
        var offset: usize = 0;
        while (offset < stream.len) : (offset += width) {
            chunks[count] = stream[offset..@min(stream.len, offset + width)];
            count += 1;
        }
        try RecordedEvents.expect("<name|café\n🌱><|ok>", chunks[0..count]);
    }
}
