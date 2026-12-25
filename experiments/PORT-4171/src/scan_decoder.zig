const std = @import("std");
const Assembler = @import("assembler.zig").Assembler;
const Event = @import("assembler.zig").Event;

/// Decodes the event stream in one forward pass with no document tree. Buffers are
/// reused, so a warmed-up stream allocates nothing per event.
pub const ScanDecoder = struct {
    allocator: std.mem.Allocator,
    sink: *Assembler,
    /// A line whose end has not arrived yet.
    partial: std.ArrayList(u8) = .empty,
    /// Data of the event being received.
    data: std.ArrayList(u8) = .empty,
    /// Decoded copies of strings that contain escapes.
    text: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(Event.ToolFragment) = .empty,
    has_data: bool = false,
    skip_lf: bool = false,

    const max_event = 16 << 20;

    pub fn init(allocator: std.mem.Allocator, sink: *Assembler) ScanDecoder {
        return .{ .allocator = allocator, .sink = sink };
    }

    pub fn deinit(self: *ScanDecoder) void {
        self.partial.deinit(self.allocator);
        self.data.deinit(self.allocator);
        self.text.deinit(self.allocator);
        self.tools.deinit(self.allocator);
    }

    pub fn feed(self: *ScanDecoder, chunk: []const u8) !void {
        var bytes = chunk;
        if (bytes.len == 0) return;
        if (self.skip_lf and bytes[0] == '\n') bytes = bytes[1..];
        self.skip_lf = false;

        var start: usize = 0;
        var lf: usize = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
        var cr: usize = std.mem.indexOfScalar(u8, bytes, '\r') orelse bytes.len;
        while (@min(lf, cr) < bytes.len) {
            const end = @min(lf, cr);
            if (self.partial.items.len == 0) {
                try self.line(bytes[start..end]);
            } else {
                try self.hold(bytes[start..end]);
                try self.line(self.partial.items);
                self.partial.clearRetainingCapacity();
            }
            start = end + 1;
            if (cr == end) {
                if (start == bytes.len) self.skip_lf = true else if (bytes[start] == '\n') start += 1;
                cr = std.mem.indexOfScalarPos(u8, bytes, start, '\r') orelse bytes.len;
            }
            if (lf < start) lf = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        }
        try self.hold(bytes[start..]);
    }

    fn hold(self: *ScanDecoder, bytes: []const u8) !void {
        if (self.partial.items.len + bytes.len > max_event) return error.BufferLimitExceeded;
        try self.partial.appendSlice(self.allocator, bytes);
    }

    fn line(self: *ScanDecoder, bytes: []const u8) !void {
        if (bytes.len == 0) {
            if (!self.has_data) return;
            self.has_data = false;
            defer self.data.clearRetainingCapacity();
            if (std.mem.eql(u8, self.data.items, "[DONE]")) return self.sink.finish();
            return self.decode(self.data.items);
        }
        if (!std.mem.startsWith(u8, bytes, "data:")) return;
        var value = bytes["data:".len..];
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (self.data.items.len + value.len > max_event) return error.BufferLimitExceeded;
        if (self.data.items.len > 0) try self.data.append(self.allocator, '\n');
        try self.data.appendSlice(self.allocator, value);
        self.has_data = true;
    }

    fn decode(self: *ScanDecoder, data: []const u8) !void {
        // Decoded text is never longer than its source, so slices stay put.
        self.text.clearRetainingCapacity();
        try self.text.ensureTotalCapacity(self.allocator, data.len);
        self.tools.clearRetainingCapacity();
        if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidResponse;

        var p: Parser = .{ .s = data, .text = &self.text };
        var e: Event = .{};
        var it = try p.object();
        while (try it.next(&p)) |key| {
            if (eql(key, "id")) {
                e.id = try p.optionalString();
            } else if (eql(key, "model")) {
                e.model = try p.optionalString();
            } else if (eql(key, "choices")) {
                try self.choices(&p, &e);
            } else if (eql(key, "usage")) {
                e.prompt_tokens = null;
                e.completion_tokens = null;
                if (!try p.takeNull()) {
                    var usage = try p.object();
                    while (try usage.next(&p)) |k| {
                        if (eql(k, "prompt_tokens")) {
                            e.prompt_tokens = try p.optionalInt();
                        } else if (eql(k, "completion_tokens")) {
                            e.completion_tokens = try p.optionalInt();
                        } else try p.skip(0);
                    }
                }
            } else if (eql(key, "error")) {
                e.failure = null;
                if (!try p.takeNull()) {
                    try p.skip(0);
                    e.failure = "";
                }
            } else try p.skip(0);
        }
        try p.end();
        e.tools = self.tools.items;
        try self.sink.apply(e);
    }

    fn choices(self: *ScanDecoder, p: *Parser, e: *Event) !void {
        self.tools.clearRetainingCapacity();
        e.content = null;
        e.reasoning = null;
        e.finish_reason = null;
        if (try p.takeNull()) return;
        var found = false;
        var list = try p.array();
        while (try list.next(p)) {
            const mark = self.tools.items.len;
            var index: u64 = 0;
            var c: Event = .{};
            var choice = try p.object();
            while (try choice.next(p)) |key| {
                if (eql(key, "index")) {
                    index = try p.optionalInt() orelse 0;
                } else if (eql(key, "finish_reason")) {
                    c.finish_reason = try p.optionalString();
                } else if (eql(key, "delta")) {
                    c.content = null;
                    c.reasoning = null;
                    self.tools.shrinkRetainingCapacity(mark);
                    if (!try p.takeNull()) try self.delta(p, &c, mark);
                } else try p.skip(0);
            }
            if (index == 0 and !found) {
                found = true;
                e.content = c.content;
                e.reasoning = c.reasoning;
                e.finish_reason = c.finish_reason;
            } else self.tools.shrinkRetainingCapacity(mark);
        }
    }

    fn delta(self: *ScanDecoder, p: *Parser, c: *Event, mark: usize) !void {
        var it = try p.object();
        while (try it.next(p)) |key| {
            if (eql(key, "content")) {
                c.content = try p.optionalString();
            } else if (eql(key, "reasoning_content")) {
                c.reasoning = try p.optionalString();
            } else if (eql(key, "tool_calls")) {
                self.tools.shrinkRetainingCapacity(mark);
                if (try p.takeNull()) continue;
                var list = try p.array();
                while (try list.next(p)) {
                    var tool: Event.ToolFragment = .{};
                    var fields = try p.object();
                    while (try fields.next(p)) |k| {
                        if (eql(k, "index")) {
                            tool.index = try p.optionalInt();
                        } else if (eql(k, "id")) {
                            tool.id = try p.optionalString();
                        } else if (eql(k, "function")) {
                            tool.name = null;
                            tool.arguments = null;
                            if (try p.takeNull()) continue;
                            var function = try p.object();
                            while (try function.next(p)) |f| {
                                if (eql(f, "name")) {
                                    tool.name = try p.optionalString();
                                } else if (eql(f, "arguments")) {
                                    tool.arguments = try p.optionalString();
                                } else try p.skip(0);
                            }
                        } else try p.skip(0);
                    }
                    try self.tools.append(self.allocator, tool);
                }
            } else try p.skip(0);
        }
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A strict JSON reader. Input is already known to be valid UTF-8.
const Parser = struct {
    s: []const u8,
    i: usize = 0,
    text: *std.ArrayList(u8),

    const Error = error{InvalidResponse};
    const max_depth = 256;

    fn space(p: *Parser) void {
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            ' ', '\t', '\r', '\n' => {},
            else => return,
        };
    }

    fn peek(p: *Parser) Error!u8 {
        p.space();
        return if (p.i < p.s.len) p.s[p.i] else error.InvalidResponse;
    }

    fn take(p: *Parser, c: u8) Error!void {
        if (try p.peek() != c) return error.InvalidResponse;
        p.i += 1;
    }

    fn word(p: *Parser, w: []const u8) Error!void {
        if (!std.mem.startsWith(u8, p.s[p.i..], w)) return error.InvalidResponse;
        p.i += w.len;
    }

    fn takeNull(p: *Parser) Error!bool {
        if (try p.peek() != 'n') return false;
        try p.word("null");
        return true;
    }

    fn end(p: *Parser) Error!void {
        p.space();
        if (p.i != p.s.len) return error.InvalidResponse;
    }

    const Object = struct {
        first: bool = true,
        fn next(self: *Object, p: *Parser) Error!?[]const u8 {
            if (try p.peek() == '}') {
                p.i += 1;
                return null;
            }
            if (!self.first) try p.take(',');
            self.first = false;
            const key = try p.string();
            try p.take(':');
            return key;
        }
    };

    const Array = struct {
        first: bool = true,
        fn next(self: *Array, p: *Parser) Error!bool {
            if (try p.peek() == ']') {
                p.i += 1;
                return false;
            }
            if (!self.first) try p.take(',');
            self.first = false;
            return true;
        }
    };

    fn object(p: *Parser) Error!Object {
        try p.take('{');
        return .{};
    }

    fn array(p: *Parser) Error!Array {
        try p.take('[');
        return .{};
    }

    fn optionalString(p: *Parser) Error!?[]const u8 {
        return if (try p.takeNull()) null else try p.string();
    }

    fn string(p: *Parser) Error![]const u8 {
        try p.take('"');
        const start = p.i;
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            '"' => {
                defer p.i += 1;
                return p.s[start..p.i];
            },
            '\\' => return p.escaped(start),
            0...0x1f => return error.InvalidResponse,
            else => {},
        };
        return error.InvalidResponse;
    }

    fn escaped(p: *Parser, start: usize) Error![]const u8 {
        const from = p.text.items.len;
        p.text.appendSliceAssumeCapacity(p.s[start..p.i]);
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            switch (c) {
                '"' => return p.text.items[from..],
                0...0x1f => return error.InvalidResponse,
                '\\' => {
                    if (p.i == p.s.len) return error.InvalidResponse;
                    const x = p.s[p.i];
                    p.i += 1;
                    p.text.appendAssumeCapacity(switch (x) {
                        '"', '\\', '/' => x,
                        'b' => 8,
                        'f' => 12,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'u' => {
                            var code: u21 = try p.hex();
                            if (code >= 0xd800 and code < 0xdc00) {
                                try p.word("\\u");
                                const low = try p.hex();
                                if (low < 0xdc00 or low > 0xdfff) return error.InvalidResponse;
                                code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                            }
                            var out: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(code, &out) catch return error.InvalidResponse;
                            p.text.appendSliceAssumeCapacity(out[0..n]);
                            continue;
                        },
                        else => return error.InvalidResponse,
                    });
                },
                else => p.text.appendAssumeCapacity(c),
            }
        }
        return error.InvalidResponse;
    }

    fn hex(p: *Parser) Error!u21 {
        if (p.s.len - p.i < 4) return error.InvalidResponse;
        var v: u21 = 0;
        for (p.s[p.i..][0..4]) |c| v = v * 16 + (std.fmt.charToDigit(c, 16) catch return error.InvalidResponse);
        p.i += 4;
        return v;
    }

    fn number(p: *Parser) Error![]const u8 {
        const start = p.i;
        if (p.i < p.s.len and p.s[p.i] == '-') p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '0') p.i += 1 else try p.digits();
        if (p.i < p.s.len and p.s[p.i] == '.') {
            p.i += 1;
            try p.digits();
        }
        if (p.i < p.s.len and (p.s[p.i] == 'e' or p.s[p.i] == 'E')) {
            p.i += 1;
            if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) p.i += 1;
            try p.digits();
        }
        return p.s[start..p.i];
    }

    fn digits(p: *Parser) Error!void {
        const start = p.i;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        if (p.i == start) return error.InvalidResponse;
    }

    fn optionalInt(p: *Parser) Error!?u64 {
        if (try p.takeNull()) return null;
        return std.fmt.parseInt(u64, try p.number(), 10) catch error.InvalidResponse;
    }

    fn skip(p: *Parser, depth: usize) Error!void {
        if (depth == max_depth) return error.InvalidResponse;
        switch (try p.peek()) {
            '{' => {
                var it = try p.object();
                while (try it.next(p)) |_| try p.skip(depth + 1);
            },
            '[' => {
                var it = try p.array();
                while (try it.next(p)) try p.skip(depth + 1);
            },
            '"' => _ = try p.string(),
            't' => try p.word("true"),
            'f' => try p.word("false"),
            'n' => try p.word("null"),
            else => _ = try p.number(),
        }
    }
};
