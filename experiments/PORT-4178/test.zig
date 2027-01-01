const std = @import("std");
const provider = @import("provider");
const provider_utils = @import("provider-utils");
const huggingface = @import("huggingface");
const hedged = @import("hedged.zig");
const mock = @import("mock.zig");
const Decoder = @import("decoder.zig").Decoder;
const lm = provider.language_model;
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const prompt = [_]provider.LanguageModelV3Message{.{
    .role = .user,
    .content = .{ .user = &.{.{ .text = .{ .text = "hello" } }} },
}};

const Seen = struct {
    text: std.ArrayList(u8) = .empty,
    tool_input: std.ArrayList(u8) = .empty,
    kinds: std.ArrayList(u8) = .empty,
    tool_calls: usize = 0,
    finishes: usize = 0,
    completions: usize = 0,
    err: ?anyerror = null,
    usage: ?u64 = null,

    fn deinit(self: *Seen) void {
        self.text.deinit(gpa);
        self.tool_input.deinit(gpa);
        self.kinds.deinit(gpa);
    }

    fn callbacks(self: *Seen) lm.LanguageModelV3.StreamCallbacks {
        return .{ .on_part = onPart, .on_error = onError, .on_complete = onComplete, .ctx = self };
    }

    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self: *Seen = @ptrCast(@alignCast(ctx.?));
        self.kinds.append(gpa, switch (part) {
            .stream_start => 'S',
            .response_metadata => 'M',
            .text_start => '<',
            .text_delta => 't',
            .text_end => '>',
            .tool_call => 'C',
            .finish => 'F',
            else => '.',
        }) catch @panic("oom");
        switch (part) {
            .text_delta => |d| self.text.appendSlice(gpa, d.delta) catch @panic("oom"),
            .tool_call => |c| {
                self.tool_calls += 1;
                self.tool_input.appendSlice(gpa, c.input) catch @panic("oom");
            },
            .finish => |f| {
                self.finishes += 1;
                self.usage = f.usage.output_tokens.total;
            },
            else => {},
        }
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *Seen = @ptrCast(@alignCast(ctx.?));
        self.err = err;
    }

    fn onComplete(ctx: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
        const self: *Seen = @ptrCast(@alignCast(ctx.?));
        self.completions += 1;
    }
};

const routes_ab = [_][]const u8{ "m:a", "m:b" };

fn settings(server: *mock.Server) hedged.Settings {
    return .{
        .base_url = server.url(),
        .api_key = "test-key",
        .routes = &routes_ab,
        .hedge_after_ms = 60,
        .retry_delay_ms = 5,
        .stall_timeout_ms = 150,
        .first_token_timeout_ms = 3000,
    };
}

const Case = struct { seen: Seen = .{}, report: hedged.Report = .{}, diag: provider.ErrorDiagnostic = .{} };

fn run(case: *Case, plan: mock.Plan, adjust: ?*const fn (*hedged.Settings) void) !void {
    var server: mock.Server = undefined;
    try server.start(gpa, io, plan);
    defer server.stop();
    var cfg = settings(&server);
    if (adjust) |f| f(&cfg);
    var model = try hedged.HedgedChatModel.init(gpa, io, cfg);
    defer model.deinit();
    model.report = &case.report;
    model.asLanguageModel().doStream(.{ .prompt = &prompt, .error_diagnostic = &case.diag }, gpa, case.seen.callbacks());
}

fn isA(r: mock.Request) bool {
    return std.mem.eql(u8, r.route, "m:a");
}

fn expectWhole(case: *Case) !void {
    try testing.expectEqual(null, case.seen.err);
    try testing.expectEqualStrings(mock.default_text, case.seen.text.items);
    try testing.expectEqual(1, case.seen.finishes);
    try testing.expectEqual(1, case.seen.completions);
}

test "healthy route streams in order, once, without a hedge" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            if (std.mem.indexOf(u8, r.head, "Bearer test-key") == null and
                std.mem.indexOf(u8, r.head, "bearer test-key") == null) return .{ .fault = .{ .status = 401 } };
            return .{};
        }
    }.plan, null);
    try expectWhole(&case);
    try testing.expectEqualStrings("SM<tttttttttt>F", case.seen.kinds.items);
    try testing.expectEqual(1, case.report.attempts);
    try testing.expectEqual(10, case.seen.usage);
}

test "events split into single bytes decode identically" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{ .split = 1 };
        }
    }.plan, null);
    try expectWhole(&case);
}

test "a slow route loses to the hedge" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            return .{ .first_token_ms = if (isA(r)) 2000 else 5 };
        }
    }.plan, null);
    try expectWhole(&case);
    try testing.expectEqualStrings("m:b", case.report.route.?);
}

test "a failing route is replaced at once" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            return if (isA(r)) .{ .fault = .{ .status = 503 } } else .{};
        }
    }.plan, struct {
        fn f(cfg: *hedged.Settings) void {
            cfg.hedge_after_ms = null;
        }
    }.f);
    try expectWhole(&case);
    try testing.expectEqual(2, case.report.attempts);
}

test "an answer cut in the middle is finished without a duplicate or a gap" {
    inline for (.{ .cut, .stall, .error_event }) |fault| {
        var case: Case = .{};
        defer case.seen.deinit();
        try run(&case, struct {
            fn plan(r: mock.Request, _: usize) mock.Behavior {
                return if (isA(r)) .{ .fault = fault, .fault_at = 4 } else .{ .split = 7 };
            }
        }.plan, null);
        try expectWhole(&case);
        try testing.expectEqual(1, case.report.takeovers);
        try testing.expectEqualStrings("m:b", case.report.route.?);
    }
}

test "a takeover that is catching up is not hedged" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            return if (isA(r)) .{ .fault = .cut, .fault_at = 8 } else .{ .gap_ms = 15 };
        }
    }.plan, null);
    try expectWhole(&case);
    try testing.expectEqual(2, case.report.attempts);
}

test "a takeover that stalls while catching up is given up quickly" {
    var case: Case = .{};
    defer case.seen.deinit();
    const before = std.Io.Clock.awake.now(io).nanoseconds;
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            if (isA(r)) return .{ .fault = .stall, .fault_at = 4 };
            return .{ .tokens = &.{ "The", " sea" } };
        }
    }.plan, null);
    try testing.expect(case.seen.err != null);
    try testing.expectEqual(0, case.seen.finishes);
    // Well under the 3 s first-token limit of these settings.
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds - before < 2 * std.time.ns_per_s);
}

test "negative control: a different answer is never spliced on" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            if (isA(r)) return .{ .fault = .cut, .fault_at = 4 };
            return .{ .tokens = &.{ "The", " tide", " never", " turns", ".", "." } };
        }
    }.plan, null);
    try testing.expect(case.seen.err != null);
    try testing.expectEqualStrings("The tide turns \"twice\"", case.seen.text.items);
    try testing.expectEqual(0, case.seen.finishes);
    try testing.expectEqual(0, case.seen.completions);
}

test "negative control: a shorter answer does not pass for the rest" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            if (isA(r)) return .{ .fault = .cut, .fault_at = 4 };
            return .{ .tokens = &.{ "The", " tide" } };
        }
    }.plan, null);
    try testing.expect(case.seen.err != null);
    try testing.expectEqual(0, case.seen.finishes);
}

test "a rejected token stops every attempt" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{ .fault = .{ .status = 401 } };
        }
    }.plan, null);
    try testing.expectEqual(error.ApiCallError, case.seen.err.?);
    try testing.expectEqual(1, case.report.attempts);
    try testing.expectEqual(401, case.diag.status_code);
    try testing.expectEqualStrings("scripted failure", case.diag.message().?);
}

test "a request every route rejects is sent once per route" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{ .fault = .{ .status = 400 } };
        }
    }.plan, null);
    try testing.expectEqual(error.ApiCallError, case.seen.err.?);
    try testing.expectEqual(2, case.report.attempts);
}

test "attempts are bounded when everything is down" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{ .fault = .{ .status = 503 } };
        }
    }.plan, null);
    try testing.expect(case.seen.err != null);
    try testing.expectEqual(4, case.report.attempts);
}

test "a tool call cut in half is never delivered" {
    var case: Case = .{};
    defer case.seen.deinit();
    try run(&case, struct {
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            const tokens = &.{ "{\\\"city\\\":", "\\\"Oslo\\\"", "}" };
            if (isA(r)) return .{ .tool = true, .tokens = tokens, .fault = .cut, .fault_at = 2 };
            return .{ .tool = true, .tokens = tokens };
        }
    }.plan, null);
    try testing.expectEqual(null, case.seen.err);
    try testing.expectEqual(1, case.seen.tool_calls);
    try testing.expectEqualStrings("{\"city\":\"Oslo\"}", case.seen.tool_input.items);
}

test "a stale pooled connection is replaced silently" {
    var server: mock.Server = undefined;
    try server.start(gpa, io, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{ .drop_connection = true };
        }
    }.plan);
    defer server.stop();
    var model = try hedged.HedgedChatModel.init(gpa, io, settings(&server));
    defer model.deinit();
    var report: hedged.Report = .{};
    model.report = &report;
    for (0..3) |_| {
        var seen: Seen = .{};
        defer seen.deinit();
        model.asLanguageModel().doStream(.{ .prompt = &prompt }, gpa, seen.callbacks());
        try testing.expectEqual(null, seen.err);
        try testing.expectEqualStrings(mock.default_text, seen.text.items);
        try testing.expectEqual(1, report.attempts);
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

test "canceling the caller cancels every attempt promptly" {
    var server: mock.Server = undefined;
    try server.start(gpa, io, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{ .first_token_ms = 20_000 };
        }
    }.plan);
    defer server.stop();
    var model = try hedged.HedgedChatModel.init(gpa, io, settings(&server));
    defer model.deinit();
    var seen: Seen = .{};
    defer seen.deinit();
    const before = std.Io.Clock.awake.now(io).nanoseconds;
    var call = try io.concurrent(struct {
        fn f(m: *hedged.HedgedChatModel, s: *Seen) void {
            m.asLanguageModel().doStream(.{ .prompt = &prompt }, gpa, s.callbacks());
        }
    }.f, .{ &model, &seen });
    try io.sleep(.fromMilliseconds(120), .awake);
    call.cancel(io);
    try testing.expectEqual(error.Canceled, seen.err.?);
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds - before < 2 * std.time.ns_per_s);
}

test "non-streaming calls return the same answer as the shipped provider" {
    var server: mock.Server = undefined;
    try server.start(gpa, io, struct {
        fn plan(_: mock.Request, _: usize) mock.Behavior {
            return .{};
        }
    }.plan);
    defer server.stop();
    var model = try hedged.HedgedChatModel.init(gpa, io, settings(&server));
    defer model.deinit();
    var http = provider_utils.http.std_client.StdHttpClient.initWithIo(gpa, io);
    var hf = huggingface.createHuggingFaceWithSettings(gpa, .{ .base_url = server.url(), .http_client = http.asInterface() });
    var shipped = hf.languageModel("m:a");

    const Take = struct {
        fn f(ctx: ?*anyopaque, r: lm.LanguageModelV3.GenerateResult) void {
            const out: *?lm.LanguageModelV3.GenerateResult = @ptrCast(@alignCast(ctx.?));
            out.* = r;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var a: ?lm.LanguageModelV3.GenerateResult = null;
    var b: ?lm.LanguageModelV3.GenerateResult = null;
    shipped.asLanguageModel().doGenerate(.{ .prompt = &prompt }, arena.allocator(), Take.f, @ptrCast(&a));
    model.asLanguageModel().doGenerate(.{ .prompt = &prompt }, arena.allocator(), Take.f, @ptrCast(&b));
    try testing.expectEqualDeep(a.?, b.?);
}

test "shipped provider: streaming is refused and settings.api_key is not sent" {
    const State = struct {
        var authorized: bool = false;
        fn plan(r: mock.Request, _: usize) mock.Behavior {
            authorized = std.mem.indexOf(u8, r.head, "configured-key") != null;
            return .{};
        }
    };
    var server: mock.Server = undefined;
    try server.start(gpa, io, State.plan);
    defer server.stop();
    var http = provider_utils.http.std_client.StdHttpClient.initWithIo(gpa, io);
    var hf = huggingface.createHuggingFaceWithSettings(gpa, .{
        .base_url = server.url(),
        .api_key = "configured-key",
        .http_client = http.asInterface(),
    });
    var model = hf.languageModel("m:a");
    var seen: Seen = .{};
    defer seen.deinit();
    model.asLanguageModel().doStream(.{ .prompt = &prompt }, gpa, seen.callbacks());
    try testing.expectEqual(error.UnsupportedStreaming, seen.err.?);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    model.asLanguageModel().doGenerate(.{ .prompt = &prompt }, arena.allocator(), struct {
        fn f(_: ?*anyopaque, _: lm.LanguageModelV3.GenerateResult) void {}
    }.f, null);
    try testing.expectEqual(1, server.requests.load(.monotonic));
    try testing.expect(!State.authorized);
}

test "decoder rejects malformed and oversized events" {
    const Null = struct {
        pub fn onText(_: @This(), _: @import("decoder.zig").Channel, _: []const u8) !void {}
        pub fn onTool(_: @This()) !void {}
    };
    var bad: Decoder = .init(gpa);
    defer bad.deinit();
    try testing.expectError(error.InvalidResponse, bad.feed("data: {not json\n\n", Null{}));
    var big: Decoder = .init(gpa);
    defer big.deinit();
    const block: [65536]u8 = @splat('x');
    const outcome = for (0..80) |_| {
        big.feed(&block, Null{}) catch |err| break err;
    } else error.NotReached;
    try testing.expectEqual(error.EventTooLarge, outcome);
}
