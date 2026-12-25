const std = @import("std");
const lm = @import("provider").language_model;
const utils = @import("provider-utils");
const fireworks = @import("fireworks");
const Assembler = @import("assembler.zig").Assembler;
const m = @import("model.zig");

const runs = 15;
/// How long each of the three tools takes. The second workload is the one early
/// dispatch should suit: the call written first is the slowest.
const workloads = [_][3]u32{ .{ 300, 300, 300 }, .{ 900, 50, 50 } };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, mode, "cpu")) return cpu(init);
    if (args.len < 3) return error.Usage; // bench cpu | bench e2e PORT | bench faults PORT
    const url = try std.fmt.allocPrint(init.arena.allocator(), "http://127.0.0.1:{d}/v1", .{try std.fmt.parseInt(u16, args[2], 10)});
    if (std.mem.eql(u8, mode, "e2e")) return e2e(init, url);
    if (std.mem.eql(u8, mode, "faults")) return faults(init, url);
    return error.Usage;
}

fn nowNs(io: std.Io, clock: std.Io.Clock) i96 {
    return clock.now(io).nanoseconds;
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

// ---------------------------------------------------------------- decoder cost

const Count = struct {
    parts: usize = 0,
    text: usize = 0,
    done: bool = false,
    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self: *Count = @ptrCast(@alignCast(ctx.?));
        self.parts += 1;
        if (part.getTextDelta()) |t| self.text += t.len;
    }
    fn onError(_: ?*anyopaque, err: anyerror) void {
        std.debug.panic("decoder failed: {s}", .{@errorName(err)});
    }
    fn onComplete(ctx: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
        @as(*Count, @ptrCast(@alignCast(ctx.?))).done = true;
    }
};

const events = 20_000;

fn cpu(init: std.process.Init) !void {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(init.gpa);
    for (0..events) |i| try stream.print(init.gpa,
        \\data: {{"id":"cmpl-000000000000","object":"chat.completion.chunk","created":1700000000,"model":"accounts/fireworks/models/synthetic","choices":[{{"index":0,"delta":{{"content":" tok{d}{s}"}},"finish_reason":null}}],"usage":null}}
        \\
        \\
    , .{ i, if (i % 8 == 0) "\\n" else "" });
    try stream.appendSlice(init.gpa, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
    std.debug.print("{d} events, {d} bytes; median of {d} runs, thread CPU time\n", .{ events, stream.items.len, runs });
    std.debug.print("{s:>8} {s:>14} {s:>14} {s:>16} {s:>16}\n", .{ "piece", "dom ns/event", "scan ns/event", "dom allocs", "scan allocs" });
    for ([_]usize{ 1, 64, 1460, 8192, 65536 }) |piece| {
        const dom = try decode(m.DomDecoder, init, stream.items, piece);
        const scan = try decode(m.ScanDecoder, init, stream.items, piece);
        if (dom.count.text != scan.count.text or dom.count.parts != scan.count.parts) return error.DecodersDisagree;
        std.debug.print("{d:>8} {d:>14.0} {d:>14.0} {d:>16} {d:>16}\n", .{ piece, dom.ns, scan.ns, dom.allocations, scan.allocations });
    }
}

const Cost = struct { ns: f64, allocations: usize, count: Count };

fn decode(comptime Decoder: type, init: std.process.Init, stream: []const u8, piece: usize) !Cost {
    var times: [runs]f64 = undefined;
    var cost: Cost = undefined;
    for (&times) |*time| {
        var counting: std.testing.FailingAllocator = .init(std.heap.c_allocator, .{});
        const a = counting.allocator();
        var count: Count = .{};
        const start = nowNs(init.io, .cpu_thread);
        var sink: Assembler = .{ .allocator = a, .dispatch = .when_complete, .out = .{ .ctx = &count, .on_part = Count.onPart, .on_error = Count.onError, .on_complete = Count.onComplete } };
        defer sink.deinit();
        var decoder: Decoder = .init(a, &sink);
        defer decoder.deinit();
        var rest = stream;
        while (rest.len > 0) {
            const n = @min(piece, rest.len);
            try decoder.feed(rest[0..n]);
            rest = rest[n..];
        }
        sink.finish();
        time.* = @as(f64, @floatFromInt(nowNs(init.io, .cpu_thread) - start)) / events;
        if (!count.done) return error.NotCompleted;
        cost = .{ .ns = 0, .allocations = counting.allocations, .count = count };
    }
    cost.ns = median(&times);
    return cost;
}

// ------------------------------------------------------- user-visible latency

/// Runs each delivered tool call on its own thread and notes when things happen.
const Agent = struct {
    io: std.Io,
    start: i96,
    tool_ms: [3]u32,
    first_output: ?f64 = null,
    ready: [3]f64 = @splat(0),
    results: [3]f64 = @splat(0),
    calls: usize = 0,
    threads: [3]std.Thread = undefined,
    bad: bool = false,
    ended: bool = false,

    fn ms(self: *Agent) f64 {
        return @as(f64, @floatFromInt(nowNs(self.io, .awake) - self.start)) / 1e6;
    }
    fn from(ctx: ?*anyopaque) *Agent {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn call(self: *Agent, input: []const u8) void {
        if (self.calls == 3) {
            self.bad = true;
            return;
        }
        // 58 path segments of the fixture: "p1/" to "p58/".
        if (!std.mem.startsWith(u8, input, "{\"path\":\"p1/p2/") or !std.mem.endsWith(u8, input, "p58/\"}")) self.bad = true;
        self.ready[self.calls] = self.ms();
        self.threads[self.calls] = std.Thread.spawn(.{}, tool, .{ self, self.calls }) catch @panic("spawn");
        self.calls += 1;
    }
    fn tool(self: *Agent, i: usize) void {
        std.Io.sleep(self.io, .fromMilliseconds(self.tool_ms[i]), .awake) catch {};
        self.results[i] = self.ms();
    }
    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self = from(ctx);
        switch (part) {
            .text_delta => if (self.first_output == null) {
                self.first_output = self.ms();
            },
            .tool_call => |c| self.call(c.input),
            else => {},
        }
    }
    fn onError(ctx: ?*anyopaque, _: anyerror) void {
        from(ctx).bad = true;
    }
    fn onComplete(ctx: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
        from(ctx).ended = true;
    }
    fn onGenerate(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
        const self = from(ctx);
        if (result == .failure) {
            self.bad = true;
            return;
        }
        self.first_output = self.ms();
        for (result.success.content) |c| if (c == .tool_call) self.call(c.tool_call.input);
        self.ended = true;
    }
};

const Design = enum { shipped, dom_at_finish, dom_when_complete, scan_when_complete };

fn e2e(init: std.process.Init, url: []const u8) !void {
    for (workloads) |tool_ms| try workload(init, url, tool_ms);
}

fn workload(init: std.process.Init, url: []const u8, tool_ms: [3]u32) !void {
    const count = std.enums.values(Design).len;
    var samples: [count][4][runs]f64 = undefined;
    // Interleaved, so drift affects every design alike.
    for (0..runs) |r| for (std.enums.values(Design), 0..) |design, d| {
        const got = try agentTurn(init, url, design, tool_ms);
        for (got, 0..) |value, k| samples[d][k][r] = value;
    };
    std.debug.print("\nmedian (max) ms over {d} runs; tools take {any} ms\n", .{ runs, tool_ms });
    std.debug.print("{s:>20} {s:>16} {s:>16} {s:>16} {s:>16}\n", .{ "design", "first output", "first call", "first result", "all results" });
    for (std.enums.values(Design), 0..) |design, d| {
        std.debug.print("{s:>20}", .{@tagName(design)});
        for (&samples[d]) |*s| {
            const mid = median(s);
            std.debug.print(" {d:>7.0} ({d:>6.0})", .{ mid, s[runs - 1] });
        }
        std.debug.print("\n", .{});
    }
}

fn agentTurn(init: std.process.Init, url: []const u8, design: Design, tool_ms: [3]u32) ![4]f64 {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    var http: utils.http.std_client.StdHttpClient = .initWithIo(init.gpa, init.io);
    var provider = fireworks.createFireworksWithSettings(init.gpa, .{ .base_url = url, .api_key = "synthetic", .http_client = http.asInterface() });
    const options: lm.LanguageModelV3CallOptions = .{ .prompt = &.{lm.systemMessage("synthetic")} };
    var agent: Agent = .{ .io = init.io, .start = nowNs(init.io, .awake), .tool_ms = tool_ms };
    const out: lm.LanguageModelV3.StreamCallbacks = .{ .ctx = &agent, .on_part = Agent.onPart, .on_error = Agent.onError, .on_complete = Agent.onComplete };
    switch (design) {
        .shipped => {
            var model = provider.languageModel("agent");
            model.doGenerate(options, arena.allocator(), Agent.onGenerate, &agent);
        },
        .dom_at_finish, .dom_when_complete => {
            var model: m.StreamingModel(m.DomDecoder) = .init(&provider, "agent", if (design == .dom_at_finish) .at_finish else .when_complete);
            model.asLanguageModel().doStream(options, arena.allocator(), out);
        },
        .scan_when_complete => {
            var model: m.StreamingModel(m.ScanDecoder) = .init(&provider, "agent", .when_complete);
            model.asLanguageModel().doStream(options, arena.allocator(), out);
        },
    }
    for (agent.threads[0..agent.calls]) |t| t.join();
    if (agent.bad or !agent.ended or agent.calls != 3) return error.WrongAnswer;
    return .{ agent.first_output.?, agent.ready[0], std.mem.min(f64, &agent.results), std.mem.max(f64, &agent.results) };
}

// --------------------------------------------------------- adverse conditions

const Outcome = struct {
    calls: usize = 0,
    text: usize = 0,
    ends: usize = 0,
    err: ?anyerror = null,
    fn from(ctx: ?*anyopaque) *Outcome {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        if (part == .tool_call) from(ctx).calls += 1;
        if (part.getTextDelta()) |t| from(ctx).text += t.len;
    }
    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        from(ctx).err = err;
        from(ctx).ends += 1;
    }
    fn onComplete(ctx: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
        from(ctx).ends += 1;
    }
};

fn faults(init: std.process.Init, url: []const u8) !void {
    std.debug.print("{s:>8} {s:>6} {s:>12} {s:>6} {s}\n", .{ "server", "design", "text bytes", "calls", "outcome" });
    for ([_][]const u8{ "agent", "dribble", "close", "reset", "inband", "429", "gzip" }) |server| {
        inline for (.{ .{ "dom", m.DomDecoder }, .{ "scan", m.ScanDecoder } }) |d| {
            var http: utils.http.std_client.StdHttpClient = .initWithIo(init.gpa, init.io);
            var provider = fireworks.createFireworksWithSettings(init.gpa, .{ .base_url = url, .http_client = http.asInterface() });
            var model: m.StreamingModel(d[1]) = .init(&provider, server, .when_complete);
            var got: Outcome = .{};
            model.asLanguageModel().doStream(.{ .prompt = &.{lm.systemMessage("synthetic")} }, init.gpa, .{ .ctx = &got, .on_part = Outcome.onPart, .on_error = Outcome.onError, .on_complete = Outcome.onComplete });
            if (got.ends != 1) return error.NotExactlyOneEnd;
            std.debug.print("{s:>8} {s:>6} {d:>12} {d:>6} {s}\n", .{ server, d[0], got.text, got.calls, if (got.err) |e| @errorName(e) else "complete" });
        }
    }
}
