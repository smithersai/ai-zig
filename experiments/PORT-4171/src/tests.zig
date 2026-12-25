const std = @import("std");
const testing = std.testing;
const sdk = @import("provider");
const lm = sdk.language_model;
const ai = @import("ai");
const fireworks = @import("fireworks");
const HttpClient = @import("provider-utils").HttpClient;
const Assembler = @import("assembler.zig").Assembler;
const Dispatch = @import("assembler.zig").Dispatch;
const m = @import("model.zig");

// Synthetic fixture: reasoning, escaped text, two parallel tool calls with
// interleaved identity, a second choice to ignore, usage in a trailing chunk.
const rich =
    \\: keep-alive
    \\
    \\data: {"id":"c1","model":"m","choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"think"}}]}
    \\
    \\data: {"id":"c1","choices":[{"index":1,"delta":{"content":"other"}},{"index":0,"delta":{"content":"A\n\"\u00e9\ud83d\ude00 é"}}],"x":[1,-2.5e3,true,null]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"t0","type":"function","function":{"name":"read","arguments":"{\"p\":\"}"}}]}}]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\\"{\",\"n\":[{}]}"}}]}}]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"t1","function":{"name":"list","arguments":""}}]}}]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{}"}}]}}]}
    \\
    \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
    \\
    \\data: {"choices":[],"usage":{"prompt_tokens":7,"completion_tokens":9}}
    \\
    \\data: [DONE]
    \\
    \\
;

const Log = struct {
    text: std.ArrayList(u8) = .empty,
    ends: usize = 0,

    fn from(ctx: ?*anyopaque) *Log {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn deinit(self: *Log) void {
        self.text.deinit(testing.allocator);
    }
    fn print(self: *Log, comptime fmt: []const u8, args: anytype) void {
        self.text.print(testing.allocator, fmt ++ "\n", args) catch @panic("oom");
    }
    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self = from(ctx);
        if (self.ends > 0) @panic("part after the end of the stream");
        switch (part) {
            .text_delta => |d| self.print("text {s}", .{d.delta}),
            .reasoning_delta => |d| self.print("reasoning {s}", .{d.delta}),
            .tool_input_start => |d| self.print("start {s} {s}", .{ d.id, d.tool_name }),
            .tool_input_delta => |d| self.print("args {s} {s}", .{ d.id, d.delta }),
            .tool_call => |d| self.print("call {s} {s} {s}", .{ d.tool_call_id, d.tool_name, d.input }),
            .finish => |d| self.print("finish {s} {?d} {?d}", .{ d.finish_reason.toString(), d.usage.input_tokens.total, d.usage.output_tokens.total }),
            .response_metadata => |d| self.print("meta {?s} {?s}", .{ d.id, d.model_id }),
            else => self.print("{s}", .{part.getType()}),
        }
    }
    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        from(ctx).ends += 1;
        from(ctx).print("error {s}", .{@errorName(err)});
    }
    fn onComplete(ctx: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {
        from(ctx).ends += 1;
        from(ctx).print("complete", .{});
    }
    fn callbacks(self: *Log) lm.LanguageModelV3.StreamCallbacks {
        return .{ .ctx = self, .on_part = onPart, .on_error = onError, .on_complete = onComplete };
    }
};

/// Runs a stream delivered as `pieces` and returns its transcript.
fn run(comptime Decoder: type, allocator: std.mem.Allocator, dispatch: Dispatch, pieces: []const []const u8) !Log {
    var log: Log = .{};
    errdefer log.deinit();
    var sink: Assembler = .{ .allocator = allocator, .out = log.callbacks(), .dispatch = dispatch };
    defer sink.deinit();
    var decoder: Decoder = .init(allocator, &sink);
    defer decoder.deinit();
    for (pieces) |piece| {
        if (sink.closed) break;
        decoder.feed(piece) catch |err| sink.fail(err);
    }
    sink.finish();
    try testing.expectEqual(1, log.ends);
    return log;
}

fn expect(dispatch: Dispatch, stream: []const u8, wanted: []const u8) !void {
    inline for (.{ m.ScanDecoder, m.DomDecoder }) |Decoder| {
        var log = try run(Decoder, testing.allocator, dispatch, &.{stream});
        defer log.deinit();
        try testing.expectEqualStrings(wanted, log.text.items);
    }
}

const rich_head =
    \\meta c1 m
    \\reasoning-start
    \\reasoning think
    \\reasoning-end
    \\text-start
    \\text A
    \\"é😀 é
    \\text-end
    \\start t0 read
    \\args t0 {"p":"}
    \\args t0 \"{","n":[{}]}
    \\
;
const rich_calls = [2][]const u8{ "tool-input-end\ncall t0 read {\"p\":\"}\\\"{\",\"n\":[{}]}\n", "tool-input-end\ncall t1 list {}\n" };

test "a call is delivered when its arguments close, or at finish when asked" {
    try expect(.when_complete, rich, rich_head ++ rich_calls[0] ++ "start t1 list\nargs t1 {}\n" ++ rich_calls[1] ++ "finish tool-calls 7 9\ncomplete\n");
    try expect(.at_finish, rich, rich_head ++ "start t1 list\nargs t1 {}\n" ++ rich_calls[0] ++ rich_calls[1] ++ "finish tool-calls 7 9\ncomplete\n");
}

test "every split point and line ending gives the same result" {
    const crlf = try std.mem.replaceOwned(u8, testing.allocator, rich, "\n", "\r\n");
    defer testing.allocator.free(crlf);
    const cr = try std.mem.replaceOwned(u8, testing.allocator, rich, "\n", "\r");
    defer testing.allocator.free(cr);
    var wanted = try run(m.ScanDecoder, testing.allocator, .when_complete, &.{rich});
    defer wanted.deinit();
    for ([_][]const u8{ rich, crlf, cr }) |stream| for (0..stream.len + 1) |i| {
        inline for (.{ m.ScanDecoder, m.DomDecoder }) |Decoder| {
            var log = try run(Decoder, testing.allocator, .when_complete, &.{ stream[0..i], stream[i..] });
            defer log.deinit();
            try testing.expectEqualStrings(wanted.text.items, log.text.items);
        }
    };
    var bytes: [rich.len][]const u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = rich[i..][0..1];
    var log = try run(m.ScanDecoder, testing.allocator, .when_complete, &bytes);
    defer log.deinit();
    try testing.expectEqualStrings(wanted.text.items, log.text.items);
}

test "a cut-off stream is never a success, at any byte" {
    const finished = std.mem.indexOf(u8, rich, "\"finish_reason\"").?;
    for (0..finished) |i| {
        var log = try run(m.ScanDecoder, testing.allocator, .when_complete, &.{rich[0..i]});
        defer log.deinit();
        try testing.expect(std.mem.endsWith(u8, log.text.items, "error IncompleteStream\n"));
    }
}

test "bad streams are rejected" {
    const call = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t\",\"function\":{\"name\":\"f\",\"arguments\":";
    const stop = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    try expect(.when_complete, "data: {\"choices\":[}\n\n", "error InvalidResponse\n");
    try expect(.when_complete, "data: {\"error\":{\"message\":\"overloaded\"}}\n\n", "error ApiCallError\n");
    try expect(.when_complete, "data: [DONE]\n\n", "error IncompleteStream\n");
    // Balanced braces are not enough: the arguments must be JSON.
    try expect(.when_complete, call ++ "\"{a}\"}}]}}]}\n\n", "start t f\nargs t {a}\nerror InvalidToolCall\n");
    // A call that was already delivered cannot grow.
    try expect(.when_complete, call ++ "\"{}\"}}]}}]}\n\n" ++ call ++ "\"{}\"}}]}}]}\n\n", "start t f\nargs t {}\ntool-input-end\ncall t f {}\nerror InvalidToolCall\n");
    try expect(.when_complete, call ++ "\"{\"}}]}}]}\n\n" ++ stop, "start t f\nargs t {\nerror InvalidToolCall\n");
    // Out of tokens in the middle of a call: finish normally, do not run it.
    try expect(.when_complete, call ++ "\"{\"}}]}}]}\n\ndata: {\"choices\":[{\"finish_reason\":\"length\"}]}\n\n", "start t f\nargs t {\nfinish length null null\ncomplete\n");
    // No-argument tools may send nothing at all.
    try expect(.when_complete, call ++ "\"\"}}]}}]}\n\n" ++ stop, "start t f\ntool-input-end\ncall t f {}\nfinish stop null null\ncomplete\n");
}

test "both decoders agree on damaged input" {
    var prng: std.Random.DefaultPrng = .init(4171);
    const random = prng.random();
    const alphabet = "{}[]\",:\\ \n\r0129eE.-+untrfalse\x00\x1f\x80\xc3\xff/";
    var buffer: [rich.len]u8 = undefined;
    var accepted: usize = 0;
    for (0..20_000) |round| {
        @memcpy(&buffer, rich);
        for (0..random.intRangeAtMost(usize, 1, 3)) |_|
            buffer[random.uintLessThan(usize, buffer.len)] = alphabet[random.uintLessThan(usize, alphabet.len)];
        const cut = random.uintAtMost(usize, buffer.len);
        const pieces = [_][]const u8{ buffer[0..cut], buffer[cut..] };
        var a = try run(m.ScanDecoder, testing.allocator, .when_complete, &pieces);
        defer a.deinit();
        var b = try run(m.DomDecoder, testing.allocator, .when_complete, &pieces);
        defer b.deinit();
        if (std.mem.endsWith(u8, a.text.items, "complete\n")) accepted += 1;
        testing.expectEqualStrings(b.text.items, a.text.items) catch |err| {
            std.debug.print("round {d}, cut {d}:\n{s}\n", .{ round, cut, buffer });
            return err;
        };
    }
    // The comparison must exercise both outcomes.
    try testing.expect(accepted > 1000 and accepted < 19_000);
}

test "allocation failure is reported and leaks nothing" {
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        var log = try run(m.ScanDecoder, failing.allocator(), .when_complete, &.{rich});
        defer log.deinit();
        if (!failing.has_induced_failure) break;
        try testing.expect(std.mem.endsWith(u8, log.text.items, "error OutOfMemory\n"));
    }
    try testing.expect(i > 3);
}

/// An in-process transport that records the request and replays a response.
const FakeHttp = struct {
    status: u16 = 200,
    headers: []const HttpClient.Header = &.{},
    body: []const u8,
    seen_body: std.ArrayList(u8) = .empty,
    seen_auth: std.ArrayList(u8) = .empty,

    fn client(self: *FakeHttp) HttpClient {
        return .{ .impl = self, .vtable = &.{ .request = request, .requestStreaming = stream, .cancel = null } };
    }
    fn deinit(self: *FakeHttp) void {
        self.seen_body.deinit(testing.allocator);
        self.seen_auth.deinit(testing.allocator);
    }
    fn record(self: *FakeHttp, req: HttpClient.Request) void {
        self.seen_body.clearRetainingCapacity();
        self.seen_auth.clearRetainingCapacity();
        self.seen_body.appendSlice(testing.allocator, req.body.?) catch @panic("oom");
        for (req.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization"))
            self.seen_auth.appendSlice(testing.allocator, h.value) catch @panic("oom");
    }
    fn request(impl: *anyopaque, req: HttpClient.Request, _: std.mem.Allocator, on_response: *const fn (?*anyopaque, HttpClient.Response) void, _: *const fn (?*anyopaque, HttpClient.HttpError) void, ctx: ?*anyopaque) void {
        const self: *FakeHttp = @ptrCast(@alignCast(impl));
        self.record(req);
        on_response(ctx, .{ .status_code = self.status, .headers = self.headers, .body = self.body });
    }
    fn stream(impl: *anyopaque, req: HttpClient.Request, _: std.mem.Allocator, cb: HttpClient.StreamCallbacks) void {
        const self: *FakeHttp = @ptrCast(@alignCast(impl));
        self.record(req);
        cb.on_headers.?(cb.ctx, self.status, self.headers);
        var rest = self.body;
        while (rest.len > 0) {
            const n = @min(rest.len, 5);
            cb.on_chunk(cb.ctx, rest[0..n]);
            rest = rest[n..];
        }
        cb.on_complete(cb.ctx);
    }
};

const Streaming = m.StreamingModel(m.ScanDecoder);

test "streamText fails on the shipped model and works on the candidate" {
    const Seen = struct {
        err: ?anyerror = null,
        completed: bool = false,
        fn onPart(_: ai.generate_text.StreamPart, _: ?*anyopaque) void {}
        fn onError(err: anyerror, ctx: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).err = err;
        }
        fn onComplete(ctx: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).completed = true;
        }
    };
    var http: FakeHttp = .{ .body = rich };
    defer http.deinit();
    var provider = fireworks.createFireworksWithSettings(testing.allocator, .{ .http_client = http.client() });

    var shipped = provider.languageModel("m");
    var candidate: Streaming = .init(&provider, "m", .when_complete);
    for ([_]lm.LanguageModelV3{ shipped.asLanguageModel(), candidate.asLanguageModel() }, 0..) |model, i| {
        var seen: Seen = .{};
        var handle = model;
        const result = try ai.streamText(testing.allocator, .{
            .model = &handle,
            .prompt = "hi",
            .callbacks = .{ .on_part = Seen.onPart, .on_error = Seen.onError, .on_complete = Seen.onComplete, .context = &seen },
        });
        defer {
            result.deinit();
            testing.allocator.destroy(result);
        }
        if (i == 0) {
            try testing.expectEqual(error.UnsupportedStreaming, seen.err.?);
            try testing.expectEqualStrings("", result.getText());
        } else {
            try testing.expectEqual(null, seen.err);
            try testing.expect(seen.completed and result.is_complete);
            try testing.expectEqualStrings("A\n\"é😀 é", result.getText());
            try testing.expectEqual(16, result.totalTokens());
        }
    }
}

test "the request is the shipped one plus stream, and carries the api_key setting" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var http: FakeHttp = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"x\"}}]}" };
    defer http.deinit();
    var provider = fireworks.createFireworksWithSettings(testing.allocator, .{ .http_client = http.client(), .api_key = "test-key" });
    const ignore = struct {
        fn f(_: ?*anyopaque, _: lm.LanguageModelV3.GenerateResult) void {}
    }.f;
    const options: lm.LanguageModelV3CallOptions = .{
        .prompt = &.{lm.systemMessage("quote \" and é")},
        .max_output_tokens = 5,
        .tools = &.{.{ .function = .{ .name = "f", .input_schema = .{ .bool = true } } }},
    };

    var shipped = provider.languageModel("m");
    shipped.doGenerate(options, arena.allocator(), ignore, null);
    // Negative control: the shipped model drops the configured key.
    try testing.expect(!std.mem.eql(u8, "Bearer test-key", http.seen_auth.items));
    const wanted = try std.fmt.allocPrint(arena.allocator(), "{{\"stream\":true,{s}", .{http.seen_body.items[1..]});

    var candidate: Streaming = .init(&provider, "m", .when_complete);
    const model = candidate.asLanguageModel();
    http.body = rich;
    var log: Log = .{};
    defer log.deinit();
    model.doStream(options, testing.allocator, log.callbacks());
    try testing.expectEqualStrings(wanted, http.seen_body.items);
    try testing.expectEqualStrings("Bearer test-key", http.seen_auth.items);
    try testing.expect(std.mem.endsWith(u8, log.text.items, "complete\n"));

    var per_call: std.StringHashMap([]const u8) = .init(arena.allocator());
    try per_call.put("authorization", "Bearer other");
    var overridden = options;
    overridden.headers = per_call;
    var log2: Log = .{};
    defer log2.deinit();
    model.doStream(overridden, testing.allocator, log2.callbacks());
    try testing.expectEqualStrings("Bearer other", http.seen_auth.items);
}

test "HTTP failures end the stream once, with a diagnostic" {
    var http: FakeHttp = .{ .status = 429, .body = "{\"error\":{\"message\":\"slow down\"}}" };
    defer http.deinit();
    var provider = fireworks.createFireworksWithSettings(testing.allocator, .{ .http_client = http.client() });
    var candidate: Streaming = .init(&provider, "m", .when_complete);
    var diagnostic: sdk.ErrorDiagnostic = .{};
    var log: Log = .{};
    defer log.deinit();
    candidate.asLanguageModel().doStream(.{ .prompt = &.{lm.systemMessage("x")}, .error_diagnostic = &diagnostic }, testing.allocator, log.callbacks());
    try testing.expectEqualStrings("stream-start\nerror ApiCallError\n", log.text.items);
    try testing.expectEqual(429, diagnostic.status_code.?);
    try testing.expect(diagnostic.is_retryable);
    try testing.expectEqualStrings("slow down", diagnostic.message().?);

    http.status = 200;
    http.body = "\x1f\x8b";
    http.headers = &.{.{ .name = "Content-Encoding", .value = "gzip" }};
    var log2: Log = .{};
    defer log2.deinit();
    candidate.asLanguageModel().doStream(.{ .prompt = &.{lm.systemMessage("x")} }, testing.allocator, log2.callbacks());
    try testing.expectEqualStrings("stream-start\nerror UnsupportedContentEncoding\n", log2.text.items);

    provider.settings.http_client = null;
    candidate = .init(&provider, "m", .when_complete);
    var log3: Log = .{};
    defer log3.deinit();
    candidate.asLanguageModel().doStream(.{ .prompt = &.{lm.systemMessage("x")} }, testing.allocator, log3.callbacks());
    try testing.expectEqualStrings("error NoHttpClient\n", log3.text.items);
}
