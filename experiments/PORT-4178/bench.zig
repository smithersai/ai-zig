//! Compares three clients on identical scripted traffic:
//!   shipped     today's provider and HTTP client (whole answer, one request)
//!   sequential  this engine without hedging or takeover: streaming + failover
//!   hedged      hedging and verified takeover
//! Latency for a given (scenario, trial, route) is fixed, so every client
//! faces the same luck. The distributions are synthetic.
const std = @import("std");
const provider = @import("provider");
const provider_utils = @import("provider-utils");
const huggingface = @import("huggingface");
const hedged = @import("hedged.zig");
const mock = @import("mock.zig");
const lm = provider.language_model;

const Scenario = enum { healthy, tail, faults, correlated, disagreeing };
const Client = enum { shipped, sequential, hedged };
const answer = mock.default_tokens ++ mock.default_tokens ++ mock.default_tokens ++ mock.default_tokens;
const answer_text = mock.default_text ++ mock.default_text ++ mock.default_text ++ mock.default_text;
const other_answer = [_][]const u8{ "The", " sea" } ++ answer[2..].*;

fn plan(r: mock.Request, _: usize) mock.Behavior {
    const at = (std.mem.indexOf(u8, r.body, "trial ") orelse return .{}) + "trial ".len;
    var fields = std.mem.tokenizeAny(u8, r.body[at..], " \"");
    const scenario = std.meta.stringToEnum(Scenario, fields.next().?).?;
    const trial = std.fmt.parseInt(u32, fields.next().?, 10) catch unreachable;

    // Correlated trouble: both routes draw the same luck.
    const route_salt: u64 = if (scenario == .correlated) 0 else std.hash.Wyhash.hash(1, r.route);
    var prng = std.Random.DefaultPrng.init(route_salt ^ (@as(u64, trial) *% 0x9E3779B97F4A7C15));
    const random = prng.random();
    var b: mock.Behavior = .{ .tokens = &answer, .gap_ms = 4, .first_token_ms = 40 + random.uintLessThan(u32, 60) };
    const dice = random.float(f32);
    const at_token = 1 + random.uintLessThan(usize, answer.len - 1);
    if (scenario != .healthy and dice < 0.10) b.first_token_ms = 800 + random.uintLessThan(u32, 1200);
    if (scenario == .faults or scenario == .disagreeing) {
        if (dice > 0.95) {
            b.fault = .{ .status = 503 };
        } else if (dice > 0.90) {
            b.fault = .cut;
            b.fault_at = at_token;
        } else if (dice > 0.87) {
            b.fault = .stall;
            b.fault_at = at_token;
        }
    }
    if (scenario == .disagreeing and std.mem.endsWith(u8, r.route, ":b")) b.tokens = &other_answer;
    return b;
}

const Trial = struct {
    io: std.Io,
    began: i96,
    first: ?i96 = null,
    ended: i96 = 0,
    failed: bool = false,
    text: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    fn now(self: *Trial) i96 {
        return std.Io.Clock.awake.now(self.io).nanoseconds;
    }
    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self: *Trial = @ptrCast(@alignCast(ctx.?));
        if (part != .text_delta) return;
        if (self.first == null) self.first = self.now();
        self.text.appendSlice(self.gpa, part.text_delta.delta) catch @panic("oom");
    }
    fn onError(ctx: ?*anyopaque, _: anyerror) void {
        const self: *Trial = @ptrCast(@alignCast(ctx.?));
        self.failed = true;
    }
    fn onComplete(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {}
    fn onGenerate(ctx: ?*anyopaque, r: lm.LanguageModelV3.GenerateResult) void {
        const self: *Trial = @ptrCast(@alignCast(ctx.?));
        switch (r) {
            .failure => self.failed = true,
            .success => |ok| {
                self.first = self.now();
                for (ok.content) |c| if (c == .text) self.text.appendSlice(self.gpa, c.text.text) catch @panic("oom");
            },
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const trials: u32 = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 100;

    var server: mock.Server = undefined;
    try server.start(gpa, io, plan);
    defer server.stop();

    std.debug.print("{d} trials per row; times in ms; first = first visible text\n", .{trials});
    std.debug.print("{s:<12}{s:<12}{s:>6}{s:>7}{s:>10}{s:>10}{s:>10}{s:>10}{s:>10}{s:>10}{s:>7}\n", .{ "scenario", "client", "ok", "wrong", "first p50", "first p90", "first p99", "total p50", "req/call", "tok/call", "conns" });
    for (std.enums.values(Scenario)) |scenario| {
        for (std.enums.values(Client)) |client| if (args.len < 3 or std.mem.eql(u8, args[2], @tagName(scenario))) try measure(gpa, io, &server, scenario, client, trials);
    }
}

fn measure(gpa: std.mem.Allocator, io: std.Io, server: *mock.Server, scenario: Scenario, client: Client, trials: u32) !void {
    server.requests.store(0, .monotonic);
    server.connections.store(0, .monotonic);
    server.tokens.store(0, .monotonic);
    var model = try hedged.HedgedChatModel.init(gpa, io, .{
        .base_url = server.url(),
        .routes = &.{ "m:a", "m:b" },
        .hedge_after_ms = if (client == .hedged) 150 else null,
        .takeover = client == .hedged,
        .stall_timeout_ms = 500,
    });
    defer model.deinit();
    var http = provider_utils.http.std_client.StdHttpClient.initWithIo(gpa, io);
    var hf = huggingface.createHuggingFaceWithSettings(gpa, .{ .base_url = server.url(), .http_client = http.asInterface() });
    var shipped = hf.languageModel("m:a");

    var firsts: std.ArrayList(f64) = .empty;
    defer firsts.deinit(gpa);
    var totals: std.ArrayList(f64) = .empty;
    defer totals.deinit(gpa);
    var ok: usize = 0;
    var wrong: usize = 0;
    for (0..trials) |n| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const text = try std.fmt.allocPrint(arena.allocator(), "trial {t} {d} ", .{ scenario, n });
        const messages = [_]provider.LanguageModelV3Message{.{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = text } }} } }};
        var t: Trial = .{ .io = io, .gpa = arena.allocator(), .began = 0 };
        t.began = t.now();
        switch (client) {
            // A stalled response would hold the shipped client for the mock's full 60 s.
            .shipped => {
                const Call = struct {
                    fn f(m: *@TypeOf(shipped), msgs: []const provider.LanguageModelV3Message, a: std.mem.Allocator, out: *Trial) void {
                        m.asLanguageModel().doGenerate(.{ .prompt = msgs }, a, Trial.onGenerate, out);
                    }
                };
                var call = try io.concurrent(Call.f, .{ &shipped, &messages, arena.allocator(), &t });
                const limit = t.began + 5 * std.time.ns_per_s;
                while (!t.failed and @atomicLoad(usize, &t.text.items.len, .acquire) == 0 and t.now() < limit)
                    try io.sleep(.fromMilliseconds(1), .awake);
                if (t.now() >= limit) call.cancel(io) else call.await(io);
            },
            else => model.asLanguageModel().doStream(.{ .prompt = &messages }, gpa, .{
                .on_part = Trial.onPart,
                .on_error = Trial.onError,
                .on_complete = Trial.onComplete,
                .ctx = &t,
            }),
        }
        t.ended = t.now();
        const whole = std.mem.eql(u8, t.text.items, answer_text) or
            (scenario == .disagreeing and std.mem.eql(u8, t.text.items, try std.mem.concat(arena.allocator(), u8, &.{ "The sea", answer_text["The tide".len..] })));
        if (!t.failed and whole) {
            ok += 1;
            try totals.append(gpa, msSince(t.began, t.ended));
        } else if (!t.failed) wrong += 1;
        if (t.first) |f| try firsts.append(gpa, msSince(t.began, f));
    }
    const count: f64 = @floatFromInt(trials);
    std.debug.print("{t:<12}{t:<12}{d:>6}{d:>7}{d:>10.0}{d:>10.0}{d:>10.0}{d:>10.0}{d:>10.2}{d:>10.1}{d:>7}\n", .{
        scenario,                                                          client,
        ok,                                                                wrong,
        percentile(firsts.items, 0.5),                                     percentile(firsts.items, 0.9),
        percentile(firsts.items, 0.99),                                    percentile(totals.items, 0.5),
        @as(f64, @floatFromInt(server.requests.load(.monotonic))) / count, @as(f64, @floatFromInt(server.tokens.load(.monotonic))) / count,
        server.connections.load(.monotonic),
    });
}

fn msSince(a: i96, b: i96) f64 {
    return @as(f64, @floatFromInt(b - a)) / std.time.ns_per_ms;
}

fn percentile(values: []f64, p: f64) f64 {
    if (values.len == 0) return std.math.nan(f64);
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    const rank: usize = @ceil(p * @as(f64, @floatFromInt(values.len)));
    return values[@max(rank, 1) - 1];
}
