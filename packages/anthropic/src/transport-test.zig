const std = @import("std");
const testing = std.testing;
const sdk = @import("provider");
const Client = @import("provider-utils").HttpClient;
const Config = @import("anthropic-config.zig").AnthropicConfig;
const Model = @import("anthropic-messages-language-model.zig").AnthropicMessagesLanguageModel;
const prepareTools = @import("anthropic-prepare-tools.zig").prepareTools;

const GenerateResult = sdk.LanguageModelV3.GenerateResult;
const Part = sdk.language_model.LanguageModelV3StreamPart;
const Tool = sdk.language_model.LanguageModelV3CallOptions.Tool;

/// Transport that keeps the last request and streams through one reused buffer
const FixtureClient = struct {
    allocator: std.mem.Allocator,
    body: []const u8,
    sent_headers: []const Client.Header = &.{},
    sent_body: []const u8 = "",
    buffer: [61]u8 = undefined,

    const vtable: Client.VTable = .{ .request = send, .requestStreaming = stream, .cancel = null };

    fn model(self: *FixtureClient, allocator: std.mem.Allocator) Model {
        return Model.init(allocator, "claude-sonnet-4-5", .{
            .provider = "anthropic.test",
            .base_url = "https://fixture.invalid/v1",
            .headers_fn = configuredHeaders,
            .http_client = .{ .impl = self, .vtable = &vtable },
        });
    }

    fn configuredHeaders(_: *const Config, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
        var headers = std.StringHashMap([]const u8).init(allocator);
        try headers.put("Anthropic-Beta", "configured, shared");
        return headers;
    }

    fn send(impl: *anyopaque, request: Client.Request, _: std.mem.Allocator, receive: *const fn (?*anyopaque, Client.Response) void, _: *const fn (?*anyopaque, Client.HttpError) void, ctx: ?*anyopaque) void {
        const self: *FixtureClient = @ptrCast(@alignCast(impl));
        self.record(request);
        receive(ctx, .{ .status_code = 200, .headers = &.{}, .body = self.body });
    }

    fn stream(impl: *anyopaque, request: Client.Request, _: std.mem.Allocator, callbacks: Client.StreamCallbacks) void {
        const self: *FixtureClient = @ptrCast(@alignCast(impl));
        self.record(request);
        if (callbacks.on_headers) |on_headers| on_headers(callbacks.ctx, 200, &.{});
        var rest = self.body;
        while (rest.len > 0) {
            const chunk = self.buffer[0..@min(self.buffer.len, rest.len)];
            @memcpy(chunk, rest[0..chunk.len]);
            callbacks.on_chunk(callbacks.ctx, chunk);
            @memset(chunk, 0);
            rest = rest[chunk.len..];
        }
        callbacks.on_complete(callbacks.ctx);
    }

    fn record(self: *FixtureClient, request: Client.Request) void {
        const headers = self.allocator.dupe(Client.Header, request.headers) catch @panic("OOM");
        for (headers) |*header| header.* = .{
            .name = self.allocator.dupe(u8, header.name) catch @panic("OOM"),
            .value = self.allocator.dupe(u8, header.value) catch @panic("OOM"),
        };
        self.sent_headers = headers;
        self.sent_body = self.allocator.dupe(u8, request.body orelse "") catch @panic("OOM");
    }
};

fn saveResult(ctx: ?*anyopaque, result: GenerateResult) void {
    const dest: *?GenerateResult = @ptrCast(@alignCast(ctx.?));
    dest.* = result;
}

const StreamLog = struct {
    allocator: std.mem.Allocator,
    parts: std.ArrayList(Part) = .empty,
    failure: ?anyerror = null,
    completed: usize = 0,

    fn callbacks(self: *StreamLog) sdk.LanguageModelV3.StreamCallbacks {
        return .{ .on_part = onPart, .on_error = onError, .on_complete = onComplete, .ctx = self };
    }

    fn onPart(ctx: ?*anyopaque, part: Part) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.parts.append(self.allocator, part) catch @panic("OOM");
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.failure = err;
    }

    fn onComplete(ctx: ?*anyopaque, _: ?sdk.LanguageModelV3.StreamCompleteInfo) void {
        const self: *StreamLog = @ptrCast(@alignCast(ctx.?));
        self.completed += 1;
    }
};

/// Recorded chunks are stored as one JSON event per line
fn eventStream(allocator: std.mem.Allocator, chunks: []const u8) ![]const u8 {
    var body = std.ArrayList(u8).empty;
    var lines = std.mem.tokenizeAny(u8, chunks, "\r\n");
    while (lines.next()) |line| {
        try body.appendSlice(allocator, "data: ");
        try body.appendSlice(allocator, line);
        try body.appendSlice(allocator, "\n\n");
    }
    return body.items;
}

test "beta flags of the configuration, the call and the tools are combined" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client: FixtureClient = .{ .allocator = a, .body = "{}" };
    var model = client.model(testing.allocator);
    var headers = std.StringHashMap([]const u8).init(a);
    try headers.put("ANTHROPIC-BETA", "per-call,shared");
    const tools = [_]Tool{.{ .provider = .{
        .id = "anthropic.code_execution_20250522",
        .name = "anthropic.code_execution",
        .args = .init(a),
    } }};
    var result: ?GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{}, .tools = &tools, .headers = headers }, a, saveResult, &result);

    var flags = std.ArrayList([]const u8).empty;
    var beta_headers: usize = 0;
    for (client.sent_headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "anthropic-beta")) continue;
        beta_headers += 1;
        var values = std.mem.splitScalar(u8, header.value, ',');
        while (values.next()) |flag| try flags.append(a, flag);
    }
    try testing.expectEqual(1, beta_headers);
    std.mem.sort([]const u8, flags.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    const expected = [_][]const u8{ "code-execution-2025-05-22", "configured", "per-call", "shared" };
    try testing.expectEqual(expected.len, flags.items.len);
    for (expected, flags.items) |flag, sent| try testing.expectEqualStrings(flag, sent);
}

test "warnings outlive the request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = [_]Tool{.{ .provider = .{ .id = "openai.web_search", .name = "openai.web_search", .args = .init(a) } }};
    const prepared = try prepareTools(a, .{ .tools = &tools });
    const expected = prepared.tool_warnings[0].other.message;

    // The storage stays mapped, so a warning that still points into it reads zeros.
    const storage = try a.alloc(u8, 256 * 1024);
    var requests = std.heap.FixedBufferAllocator.init(storage);
    var client: FixtureClient = .{ .allocator = a, .body = "{}" };
    var model = client.model(requests.allocator());
    var result: ?GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{}, .tools = &tools }, a, saveResult, &result);
    @memset(storage, 0);
    try testing.expectEqualStrings(expected, result.?.success.warnings[0].other.message);

    requests.reset();
    client.body = "data: {\"type\":\"message_stop\"}\n\n";
    var log: StreamLog = .{ .allocator = a };
    model.asLanguageModel().doStream(.{ .prompt = &.{}, .tools = &tools }, a, log.callbacks());
    @memset(storage, 0);
    try testing.expectEqual(null, log.failure);
    try testing.expectEqualStrings(expected, log.parts.items[0].stream_start.warnings[0].other.message);
}

test "generate skips unknown blocks and marks tools that Anthropic ran" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client: FixtureClient = .{ .allocator = a, .body =
        \\{"id":"m1","type":"message","role":"assistant","model":"served","content":[
        \\{"type":"text","text":"Before"},
        \\{"type":"server_tool_use","id":"srvtoolu_1","name":"web_search","input":{"query":"zig"}},
        \\{"type":"web_search_tool_result","tool_use_id":"srvtoolu_1","content":[{"type":"web_search_result","url":"https://example.invalid","page_age":null}]},
        \\{"type":"mcp_tool_use","id":"mcptoolu_1","name":"echo","server_name":"echo","input":{}},
        \\{"type":"mcp_tool_result","tool_use_id":"mcptoolu_1","is_error":false,"content":[]},
        \\{"type":"future_block","payload":{"n":1}},
        \\{"type":"tool_use","id":"toolu_1","name":"weather","input":{"city":"Paris"}},
        \\{"type":"text","text":"After"}],
        \\"stop_reason":"tool_use","stop_sequence":null,"usage":{"input_tokens":3,"output_tokens":2}}
    };
    var model = client.model(testing.allocator);
    var result: ?GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{} }, a, saveResult, &result);

    const content = result.?.success.content;
    try testing.expectEqual(4, content.len);
    try testing.expectEqualStrings("Before", content[0].text.text);
    try testing.expectEqualStrings("srvtoolu_1", content[1].tool_call.tool_call_id);
    try testing.expect(content[1].tool_call.provider_executed);
    try testing.expectEqualStrings("toolu_1", content[2].tool_call.tool_call_id);
    try testing.expect(!content[2].tool_call.provider_executed);
    try testing.expectEqualStrings("After", content[3].text.text);
}

test "stream ignores unknown blocks, deltas and events" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client: FixtureClient = .{ .allocator = a, .body = try eventStream(a,
        \\{"type":"message_start","message":{"id":"m1","model":"served","content":[],"usage":{"input_tokens":3,"output_tokens":1}}}
        \\{"type":"content_block_start","index":0,"content_block":{"type":"future_block","payload":{"n":1}}}
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hidden"}}
        \\{"type":"content_block_stop","index":0}
        \\{"type":"future_event","payload":{"n":1}}
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
        \\{"type":"content_block_delta","index":1,"delta":{"type":"future_delta","payload":[1]}}
        \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"shown"}}
        \\{"type":"content_block_stop","index":1}
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}
        \\{"type":"message_stop"}
    ) };
    var model = client.model(testing.allocator);
    var log: StreamLog = .{ .allocator = a };
    model.asLanguageModel().doStream(.{ .prompt = &.{} }, a, log.callbacks());

    try testing.expectEqual(null, log.failure);
    const expected = [_]std.meta.Tag(Part){ .stream_start, .response_metadata, .text_start, .text_delta, .text_end, .finish };
    try testing.expectEqual(expected.len, log.parts.items.len);
    for (expected, log.parts.items) |tag, part| try testing.expectEqual(tag, std.meta.activeTag(part));
    try testing.expectEqualStrings("shown", log.parts.items[3].text_delta.delta);
    try testing.expectEqual(2, log.parts.items[5].finish.usage.output_tokens.total.?);
}

test "recorded streams keep their text and mark tools that Anthropic ran" {
    inline for (.{ "anthropic-mcp.1", "anthropic-web-search-tool.1", "anthropic-web-fetch-tool.1", "anthropic-code-execution-20250825.2" }) |name| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const chunks = @embedFile("__fixtures__/" ++ name ++ ".chunks.txt");

        var expected = std.ArrayList(u8).empty;
        var expected_calls = std.ArrayList(u8).empty;
        var in_server_tool = false;
        var lines = std.mem.tokenizeAny(u8, chunks, "\r\n");
        while (lines.next()) |line| {
            const event = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
            if (event.object.get("content_block")) |block| {
                in_server_tool = std.mem.eql(u8, block.object.get("type").?.string, "server_tool_use");
                if (in_server_tool) try expected_calls.print(a, "\n{s} {s} ", .{ block.object.get("id").?.string, block.object.get("name").?.string });
            }
            const delta = event.object.get("delta") orelse continue;
            if (delta.object.get("partial_json")) |part| {
                if (in_server_tool) try expected_calls.appendSlice(a, part.string);
            }
            if (delta.object.get("text")) |part| try expected.appendSlice(a, part.string);
        }

        var client: FixtureClient = .{ .allocator = a, .body = try eventStream(a, chunks) };
        var model = client.model(testing.allocator);
        var log: StreamLog = .{ .allocator = a };
        model.asLanguageModel().doStream(.{ .prompt = &.{} }, a, log.callbacks());

        try testing.expectEqual(null, log.failure);
        try testing.expectEqual(1, log.completed);
        var text = std.ArrayList(u8).empty;
        var calls = std.ArrayList(u8).empty;
        for (log.parts.items) |part| switch (part) {
            .text_delta => |delta| try text.appendSlice(a, delta.delta),
            .tool_input_start => |start| try testing.expect(start.provider_executed),
            .tool_call => |call| {
                try testing.expect(call.provider_executed);
                try calls.print(a, "\n{s} {s} {s}", .{ call.tool_call_id, call.tool_name, call.input });
            },
            .@"error" => return error.UnexpectedPart,
            else => {},
        };
        try testing.expect(text.items.len > 0);
        try testing.expectEqualStrings(expected.items, text.items);
        // MCP calls are a different block kind, which is still skipped
        try testing.expectEqual(!std.mem.startsWith(u8, name, "anthropic-mcp"), calls.items.len > 0);
        try testing.expectEqualStrings(expected_calls.items, calls.items);
        try testing.expectEqual(.stop, log.parts.getLast().finish.finish_reason);
    }
}

test "Anthropic tools are reported and leave no tool choice behind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = [_]Tool{
        .{ .provider = .{ .id = "anthropic.web_search_20250305", .name = "anthropic.web_search", .args = .init(a) } },
        .{ .provider = .{ .id = "anthropic.bash_20250124", .name = "bash", .args = .init(a) } },
    };
    var client: FixtureClient = .{ .allocator = a, .body = "{}" };
    var model = client.model(testing.allocator);
    var result: ?GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{}, .tools = &tools, .tool_choice = .required }, a, saveResult, &result);

    const warnings = result.?.success.warnings;
    try testing.expectEqual(tools.len, warnings.len);
    try testing.expectEqualStrings("Anthropic tool 'anthropic.web_search' was not sent, since this provider does not support it", warnings[0].other.message);
    try testing.expectEqualStrings("Anthropic tool 'bash' was not sent, since this provider does not support it", warnings[1].other.message);
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, a, client.sent_body, .{});
    try testing.expect(!sent.object.contains("tools"));
    try testing.expect(!sent.object.contains("tool_choice"));
}

test "a call that Anthropic ran is not sent back as a client tool call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client: FixtureClient = .{ .allocator = a, .body = "{}" };
    var model = client.model(testing.allocator);
    var result: ?GenerateResult = null;
    model.asLanguageModel().doGenerate(.{ .prompt = &.{
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .tool_call = .{ .tool_call_id = "srvtoolu_1", .tool_name = "web_search", .input = .{ .object = .init(a) }, .provider_executed = true } },
        } } },
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .tool_call = .{ .tool_call_id = "srvtoolu_2", .tool_name = "web_search", .input = .{ .object = .init(a) }, .provider_executed = true } },
            .{ .tool_call = .{ .tool_call_id = "toolu_1", .tool_name = "lookup", .input = .{ .object = .init(a) } } },
        } } },
    } }, a, saveResult, &result);

    try testing.expectEqual(2, result.?.success.warnings.len);
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, a, client.sent_body, .{});
    const messages = sent.object.get("messages").?.array.items;
    try testing.expectEqual(1, messages.len);
    const content = messages[0].object.get("content").?.array.items;
    try testing.expectEqual(1, content.len);
    try testing.expectEqualStrings("toolu_1", content[0].object.get("id").?.string);
}
