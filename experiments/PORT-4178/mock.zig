//! Loopback stand-in for a chat completions router. A plan decides, per
//! route and prompt, how fast the answer comes and how it goes wrong.
const std = @import("std");
const Io = std.Io;

pub const Behavior = struct {
    first_token_ms: u32 = 0,
    gap_ms: u32 = 0,
    /// Events, sent one per token.
    tokens: []const []const u8 = &default_tokens,
    fault: Fault = .none,
    /// Token index at which a streaming fault happens.
    fault_at: usize = 0,
    /// Split every event into writes of this many bytes. 0 sends it whole.
    split: usize = 0,
    tool: bool = false,
    /// Close the connection after the answer without announcing it.
    drop_connection: bool = false,

    pub const Fault = union(enum) { none, status: u16, cut, stall, error_event };
};

pub const default_tokens = [_][]const u8{ "The", " tide", " turns", " \\\"twice\\\"", " a", " day", " \\u2014", " caf\\u00e9", " \\ud83c\\udf0a", "." };
pub const default_text = "The tide turns \"twice\" a day \u{2014} caf\u{e9} \u{1f30a}.";

pub const Request = struct {
    route: []const u8,
    body: []const u8,
    head: []const u8,
    stream: bool,
};

pub const Plan = *const fn (request: Request, nth: usize) Behavior;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    plan: Plan,
    listener: Io.net.Server,
    group: Io.Group = .init,
    requests: std.atomic.Value(usize) = .init(0),
    connections: std.atomic.Value(usize) = .init(0),
    tokens: std.atomic.Value(usize) = .init(0),
    url_buffer: [64]u8 = undefined,

    pub fn start(self: *Server, gpa: std.mem.Allocator, io: Io, plan: Plan) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .gpa = gpa, .io = io, .plan = plan, .listener = try address.listen(io, .{}) };
        try self.group.concurrent(io, acceptLoop, .{self});
    }

    pub fn stop(self: *Server) void {
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
    }

    pub fn url(self: *Server) []const u8 {
        return std.fmt.bufPrint(&self.url_buffer, "http://127.0.0.1:{d}/v1", .{self.listener.socket.address.ip4.port}) catch unreachable;
    }

    fn acceptLoop(self: *Server) Io.Cancelable!void {
        while (true) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            _ = self.connections.fetchAdd(1, .monotonic);
            self.group.concurrent(self.io, serve, .{ self, stream }) catch stream.close(self.io);
        }
    }

    fn serve(self: *Server, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var in: [16 * 1024]u8 = undefined;
        var out: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in);
        var writer = stream.writer(self.io, &out);
        while (true) {
            const again = self.answer(&reader.interface, &writer.interface) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                return;
            };
            if (!again) return;
        }
    }

    fn answer(self: *Server, r: *Io.Reader, w: *Io.Writer) !bool {
        const io = self.io;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var head: std.ArrayList(u8) = .empty;
        var length: usize = 0;
        while (true) {
            const line = try r.takeDelimiterInclusive('\n');
            if (line.len <= 2) break;
            try head.appendSlice(arena, line);
            if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \r\n"), 10);
        }
        const body = try r.readAlloc(arena, length);
        const parsed = try std.json.parseFromSliceLeaky(struct { model: []const u8, stream: bool = false }, arena, body, .{ .ignore_unknown_fields = true });
        const nth = self.requests.fetchAdd(1, .monotonic);
        const plan = self.plan(.{ .route = parsed.model, .body = body, .head = head.items, .stream = parsed.stream }, nth);

        try sleep(io, plan.first_token_ms);
        if (plan.fault == .status) {
            const text = "{\"error\":{\"message\":\"scripted failure\"}}";
            try w.print("HTTP/1.1 {d} Scripted\r\nContent-Length: {d}\r\n\r\n{s}", .{ plan.fault.status, text.len, text });
            try w.flush();
            return true;
        }
        if (!parsed.stream) {
            // The whole answer arrives after the last token would have.
            for (plan.tokens, 0..) |_, i| {
                if (plan.fault != .none and i == plan.fault_at) {
                    if (plan.fault == .stall) try sleep(io, 60_000);
                    return false;
                }
                try sleep(io, plan.gap_ms);
            }
            _ = self.tokens.fetchAdd(plan.tokens.len, .monotonic);
            const content = try std.mem.concat(arena, u8, plan.tokens);
            const json = try std.fmt.allocPrint(arena, "{{\"id\":\"r\",\"model\":\"m\",\"choices\":[{{\"message\":{{\"content\":\"{s}\"}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":7,\"completion_tokens\":{d}}}}}", .{ content, plan.tokens.len });
            try w.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ json.len, json });
            try w.flush();
            return true;
        }

        try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n");
        try chunk(w, plan.split, ": keep-alive\r\n\r\ndata: {\"id\":\"r\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\r\n\r\n");
        for (plan.tokens, 0..) |token, i| {
            if (i > 0) try sleep(io, plan.gap_ms);
            if (i == plan.fault_at) switch (plan.fault) {
                .cut => return false,
                .stall => {
                    try sleep(io, 60_000);
                    return false;
                },
                .error_event => {
                    try chunk(w, 0, "data: {\"error\":{\"message\":\"scripted\"}}\n\n");
                    return false;
                },
                else => {},
            };
            const event = if (plan.tool)
                try std.fmt.allocPrint(arena, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_1\",\"function\":{{\"name\":\"{s}\",\"arguments\":\"{s}\"}}}}]}}}}]}}\n\n", .{ if (i == 0) "lookup" else "", token })
            else
                try std.fmt.allocPrint(arena, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"{s}\"}}}}]}}\n\n", .{token});
            try chunk(w, plan.split, event);
            _ = self.tokens.fetchAdd(1, .monotonic);
        }
        const tail = try std.fmt.allocPrint(arena, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}\n\ndata: {{\"choices\":[],\"usage\":{{\"prompt_tokens\":7,\"completion_tokens\":{d}}}}}\n\ndata: [DONE]\n\n", .{ if (plan.tool) "tool_calls" else "stop", plan.tokens.len });
        try chunk(w, plan.split, tail);
        try w.writeAll("0\r\n\r\n");
        try w.flush();
        return !plan.drop_connection;
    }

    fn chunk(w: *Io.Writer, split: usize, data: []const u8) !void {
        var rest = data;
        while (rest.len > 0) {
            const n = if (split == 0) rest.len else @min(split, rest.len);
            try w.print("{x}\r\n{s}\r\n", .{ n, rest[0..n] });
            try w.flush();
            rest = rest[n..];
        }
    }

    fn sleep(io: Io, n: u32) !void {
        if (n > 0) try io.sleep(.fromMilliseconds(n), .awake);
    }
};
