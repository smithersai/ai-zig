const std = @import("std");
const testing = std.testing;
const sdk = @import("provider");
const utils = @import("provider-utils");
const agent = @import("agent.zig");
const evidence = @import("evidence.zig");
const lm = sdk.language_model;
const Http = utils.HttpClient;

const Log = struct {
    out: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,

    fn on(ctx: *anyopaque, c: evidence.Claim) anyerror!void {
        const s: *Log = @ptrCast(@alignCast(ctx));
        try s.out.print(s.a, "{s}|{?d}|{s}\n", .{ @tagName(c.verdict), c.source, c.text });
    }
};

const sources = [_]agent.Source{
    .{ .id = 1, .url = "https://a.invalid", .title = "Mill report", .snippet = "Dovel Mill produced 3.25 million bricks in 2024. Output rose 4% on the year." },
    .{ .id = 2, .url = "https://b.invalid", .title = "Guide", .snippet = "The caf\u{e9} at Dovel Mill is closed in winter." },
};

/// Feeds `text` in pieces of `step` bytes; sources come first or last.
fn check(gpa: std.mem.Allocator, text: []const u8, step: usize, late: bool, given: []const agent.Source) ![]u8 {
    var log: Log = .{ .a = gpa };
    errdefer log.out.deinit(gpa);
    var ledger = evidence.Ledger.init(gpa, .{ .ctx = &log, .on_claim = Log.on });
    defer ledger.deinit();
    if (!late) for (given) |s| try ledger.addSource(s);
    var i: usize = 0;
    while (i < text.len) : (i += step) try ledger.addText(text[i..@min(text.len, i + step)]);
    if (late) for (given) |s| try ledger.addSource(s);
    if (late) try ledger.sourcesReady();
    try ledger.finish();
    return log.out.toOwnedSlice(gpa);
}

fn expectClaims(expected: []const u8, text: []const u8) !void {
    const got = try check(testing.allocator, text, text.len, false, &sources);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

const answer =
    \\## Dovel Mill
    \\Dovel Mill made about 3.3 million bricks in 2024.[1] Dr. Orr did not comment on that. Output fell 4%. [1]
    \\- The café is closed in winter [2].
    \\- The café is closed in winter.[web:1]
    \\```
    \\x[1] = y[2]. z
    \\```
    \\See `row[1]` or [1](https://c.invalid) for other tables. Entry costs nine crowns [1, 2]. A chapel stands nearby.[8]
;
const answer_claims =
    \\supported|1|Dovel Mill made about 3.3 million bricks in 2024.[1]
    \\uncited|null|Dr. Orr did not comment on that.
    \\contradicted|1|Output fell 4%. [1]
    \\supported|2|The café is closed in winter [2].
    \\misattributed|2|The café is closed in winter.[web:1]
    \\uncited|null|See `row[1]` or [1](https://c.invalid) for other tables.
    \\unsupported|1|Entry costs nine crowns [1, 2].
    \\missing_source|null|A chapel stands nearby.[8]
    \\
;

test "claims carry the verdict of the source they cite" {
    try expectClaims(answer_claims, answer);
}

test "every chunk size and late sources give the same claims" {
    for (1..answer.len + 1) |step| for ([_]bool{ false, true }) |late| {
        const got = try check(testing.allocator, answer, step, late, &sources);
        defer testing.allocator.free(got);
        if (!late) {
            try testing.expectEqualStrings(answer_claims, got);
            continue;
        }
        // Claims without a marker need no source, so they are reported first.
        try testing.expectEqual(answer_claims.len, got.len);
        var lines = std.mem.splitScalar(u8, answer_claims, '\n');
        while (lines.next()) |line| try testing.expect(std.mem.indexOf(u8, got, line) != null);
    };
}

test "a claim waits for its marker and is not judged early" {
    var log: Log = .{ .a = testing.allocator };
    defer log.out.deinit(testing.allocator);
    var ledger = evidence.Ledger.init(testing.allocator, .{ .ctx = &log, .on_claim = Log.on });
    defer ledger.deinit();
    for (sources) |s| try ledger.addSource(s);
    for ([_][]const u8{ "Output rose 4", "%", ".", " ", "[", "1", "]" }) |d| try ledger.addText(d);
    try testing.expectEqualStrings("", log.out.items);
    try ledger.addText(" ");
    try testing.expectEqualStrings("", log.out.items); // "[2]" could still follow
    try ledger.addText("T");
    try testing.expectEqualStrings("supported|1|Output rose 4%. [1]\n", log.out.items);
}

test "a source number used twice for different pages is never trusted" {
    const clash = [_]agent.Source{ sources[0], .{ .id = 1, .url = "https://z.invalid", .snippet = "Something else." } };
    const got = try check(testing.allocator, "Output rose 4%.[1]", 5, false, &clash);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("unverifiable|1|Output rose 4%.[1]\n", got);
}

test "a rounded figure passes and a wrongly rounded one does not" {
    try expectClaims("supported|1|Dovel Mill produced 3.25 million bricks.[1]\n", "Dovel Mill produced 3.25 million bricks.[1]");
    try expectClaims("supported|1|Dovel Mill produced 3,250,000 bricks.[1]\n", "Dovel Mill produced 3,250,000 bricks.[1]");
    try expectClaims("contradicted|1|Dovel Mill produced 3.4 million bricks.[1]\n", "Dovel Mill produced 3.4 million bricks.[1]");
}

test "hostile or odd text is survivable" {
    for ([_][]const u8{ "[", "[1", "[[[1]]]", "...", "```", "``", "[99999999999999999999].", "\xff\xfe [1].", "$", &(@as([400]u8, @splat(0x39)) ++ "% [1]".*), "%[1]\n\n\n[2]." }) |text| {
        for (1..4) |step| testing.allocator.free(try check(testing.allocator, text, step, false, &sources));
    }
}

fn allocations(gpa: std.mem.Allocator) !void {
    gpa.free(try check(gpa, answer, 7, true, &sources));
}

test "running out of memory is an error, not a leak or a wrong verdict" {
    try testing.checkAllAllocationFailures(testing.allocator, allocations, .{});
}

/// Replays one HTTP response and keeps the request for inspection.
const Replay = struct {
    status: u16 = 200,
    body: []const u8,
    step: usize = 11,
    calls: usize = 0,
    url: [128]u8 = undefined,
    url_len: usize = 0,
    sent: [1024]u8 = undefined,
    sent_len: usize = 0,
    auth: [64]u8 = undefined,
    auth_len: usize = 0,

    fn client(self: *Replay) Http {
        return .{ .impl = self, .vtable = &.{ .request = oneShot, .requestStreaming = streaming, .cancel = null } };
    }

    fn oneShot(_: *anyopaque, _: Http.Request, _: std.mem.Allocator, _: *const fn (?*anyopaque, Http.Response) void, _: *const fn (?*anyopaque, Http.HttpError) void, _: ?*anyopaque) void {
        unreachable;
    }

    fn streaming(p: *anyopaque, req: Http.Request, _: std.mem.Allocator, cb: Http.StreamCallbacks) void {
        const self: *Replay = @ptrCast(@alignCast(p));
        self.calls += 1;
        self.url_len = (std.fmt.bufPrint(&self.url, "{s}", .{req.url}) catch unreachable).len;
        self.sent_len = (std.fmt.bufPrint(&self.sent, "{s}", .{req.body.?}) catch unreachable).len;
        for (req.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            self.auth_len = (std.fmt.bufPrint(&self.auth, "{s}", .{h.value}) catch unreachable).len;
        };
        cb.on_headers.?(cb.ctx, self.status, &.{});
        var i: usize = 0;
        while (i < self.body.len) : (i += self.step) cb.on_chunk(cb.ctx, self.body[i..@min(self.body.len, i + self.step)]);
        cb.on_complete(cb.ctx);
    }
};

const prompt: lm.LanguageModelV3Prompt = &.{.{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = "hi" } }} } }};

const Got = struct {
    fn f(ctx: ?*anyopaque, r: lm.LanguageModelV3.GenerateResult) void {
        const slot: *?lm.LanguageModelV3.GenerateResult = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(slot.* == null);
        slot.* = r;
    }
};

test "the SDK interface returns text once, each source once, and usage" {
    var replay: Replay = .{ .body =
        \\data: {"type":"response.reasoning.search_results","results":[{"id":4,"url":"https://a.invalid","title":"A","snippet":"s"}]}
        \\
        \\data: {"type":"response.output_text.delta","item_id":"m","content_index":0,"delta":"Hel"}
        \\
        \\data: {"type":"response.output_text.done","item_id":"m","content_index":0,"text":"Hello"}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":3,"output_tokens":2},"output":[{"type":"search_results","results":[{"id":4,"url":"https://a.invalid","title":"A","snippet":"s"}]},{"type":"finance_results","results":{"odd":1}},{"type":"message","id":"m","content":[{"type":"output_text","text":"Hello"}]}]}}
        \\
        \\
    };
    var model: agent.AgentModel = .{ .allocator = testing.allocator, .model_id = "low", .settings = .{ .http_client = replay.client(), .api_key = "k", .base_url = "https://x.invalid/" } };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result: ?lm.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = prompt }, arena.allocator(), Got.f, &result);
    const ok = result.?.success;
    try testing.expectEqual(2, ok.content.len);
    try testing.expectEqualStrings("Hello", ok.content[0].text.text);
    try testing.expectEqualStrings("4", ok.content[1].source.id);
    try testing.expectEqualStrings("https://a.invalid", ok.content[1].source.data.url.url);
    try testing.expectEqual(5, ok.usage.totalTokens());
    try testing.expectEqualStrings("https://x.invalid/v1/agent", replay.url[0..replay.url_len]);
    try testing.expectEqualStrings("Bearer k", replay.auth[0..replay.auth_len]);
    try testing.expectEqualStrings(
        \\{"preset":"low","input":[{"type":"message","role":"user","content":"hi"}],"stream":true}
    , replay.sent[0..replay.sent_len]);
}

test "a cut stream, a failed response and an HTTP error never look like answers" {
    const cases = [_]struct { status: u16, body: []const u8, err: anyerror }{
        .{ .status = 200, .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hi\"}\n\n", .err = error.IncompleteStream },
        .{ .status = 200, .body = "", .err = error.IncompleteStream },
        .{ .status = 200, .body = "data: {\"type\":\"response.failed\",\"error\":{\"message\":\"no\"}}\n\n", .err = error.ApiCallError },
        .{ .status = 429, .body = "{\"error\":{\"message\":\"no\"}}", .err = error.ApiCallError },
    };
    for (cases) |case| {
        var replay: Replay = .{ .status = case.status, .body = case.body };
        var diag: sdk.ErrorDiagnostic = .{};
        var model: agent.AgentModel = .{ .allocator = testing.allocator, .model_id = "low", .settings = .{ .http_client = replay.client() } };
        var result: ?lm.LanguageModelV3.GenerateResult = null;
        model.asLanguageModel().doGenerate(.{ .prompt = prompt, .error_diagnostic = &diag }, testing.allocator, Got.f, &result);
        try testing.expectEqual(case.err, result.?.failure);
        try testing.expect(diag.kind != .none and diag.message() != null);
        if (case.status == 429) try testing.expect(diag.is_retryable);
    }
}

test "retired Sonar ids are refused before a request is sent" {
    var replay: Replay = .{ .body = "" };
    var diag: sdk.ErrorDiagnostic = .{};
    var model: agent.AgentModel = .{ .allocator = testing.allocator, .model_id = "sonar-pro", .settings = .{ .http_client = replay.client() } };
    var result: ?lm.LanguageModelV3.GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = prompt, .error_diagnostic = &diag }, testing.allocator, Got.f, &result);
    try testing.expectEqual(error.LegacyModelId, result.?.failure);
    try testing.expectEqual(0, replay.calls);
}
