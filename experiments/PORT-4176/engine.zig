//! Experimental Groq agent-turn engine (PORT-4176). Not wired into packages/groq.
//!
//! One loop, two independent switches, so that every gain can be attributed:
//!   transport: .repo   provider-utils HttpClient, a new connection per request
//!              .warm   one std.http.Client whose connection survives across turns
//!   dispatch:  .at_finish  run tools once the model turn has ended
//!              .early      run a tool as soon as its argument object closes, while
//!                          the rest of the turn is still streaming
//!
//! Early dispatch is speculative, so it only applies to tools declared
//! `.read_only`. Tools with side effects always wait for a clean end of turn.

const std = @import("std");
const provider_utils = @import("provider-utils");
const HttpClient = provider_utils.HttpClient;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Transport = enum { repo, warm };
pub const Dispatch = enum { at_finish, early };

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema text of the parameters object.
    parameters: []const u8,
    /// Defaults to the safe choice: never started speculatively.
    effect: enum { read_only, side_effect } = .side_effect,
    ctx: ?*anyopaque = null,
    /// Called on its own thread. The result is owned by `allocator`.
    run: *const fn (ctx: ?*anyopaque, allocator: Allocator, arguments: []const u8) anyerror![]const u8,
};

pub const Options = struct {
    base_url: []const u8,
    model: []const u8,
    api_key: []const u8,
    tools: []const Tool = &.{},
    transport: Transport = .warm,
    dispatch: Dispatch = .early,
    max_steps: usize = 16,
    max_calls_per_turn: usize = 64,
    max_line_bytes: usize = 1 << 20,
    on_text: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
    on_text_ctx: ?*anyopaque = null,
};

/// Times are nanoseconds since `Agent.run` was called.
pub const Metrics = struct {
    first_text_ns: ?u64 = null,
    first_tool_ns: ?u64 = null,
    total_ns: u64 = 0,
    /// CPU-side time spent framing and decoding SSE events.
    decode_ns: u64 = 0,
    turns: usize = 0,
    events: usize = 0,
    tools_run: usize = 0,
    stale_retries: usize = 0,
    http_status: u16 = 0,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
};

/// Finds the end of a streamed JSON object in O(bytes), without re-parsing the
/// prefix on every delta. Only delimits: the text is validated before use.
pub const ObjectScanner = struct {
    depth: u32 = 0,
    in_string: bool = false,
    escaped: bool = false,
    state: enum { before, inside, closed } = .before,

    pub fn feed(self: *ObjectScanner, bytes: []const u8) error{InvalidToolArguments}!void {
        for (bytes) |c| switch (self.state) {
            .before, .closed => switch (c) {
                ' ', '\t', '\r', '\n' => {},
                '{' => {
                    if (self.state == .closed) return error.InvalidToolArguments;
                    self.state = .inside;
                    self.depth = 1;
                },
                else => return error.InvalidToolArguments,
            },
            .inside => if (self.in_string) {
                if (self.escaped) {
                    self.escaped = false;
                } else if (c == '\\') {
                    self.escaped = true;
                } else if (c == '"') {
                    self.in_string = false;
                }
            } else switch (c) {
                '"' => self.in_string = true,
                '{', '[' => self.depth += 1,
                '}', ']' => {
                    self.depth -= 1;
                    if (self.depth == 0) self.state = .closed;
                },
                else => {},
            },
        };
    }
};

const Call = struct {
    index: u32,
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: std.ArrayList(u8) = .empty,
    scanner: ObjectScanner = .{},
    thread: ?std.Thread = null,
    started: bool = false,
    output: []const u8 = "",
    failure: ?anyerror = null,

    fn execute(call: *Call, tool: Tool, allocator: Allocator) void {
        call.output = tool.run(tool.ctx, allocator, call.arguments.items) catch |err| {
            call.failure = err;
            return;
        };
    }

    fn join(call: *Call) void {
        if (call.thread) |t| t.join();
        call.thread = null;
    }
};

// Wire types: only the fields the engine acts on.
const Usage = struct { prompt_tokens: u64 = 0, completion_tokens: u64 = 0 };
const Event = struct {
    choices: []const struct {
        index: u32 = 0,
        delta: struct {
            content: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                index: u32 = 0,
                id: ?[]const u8 = null,
                function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
            } = null,
        } = .{},
        finish_reason: ?[]const u8 = null,
    } = &.{},
    usage: ?Usage = null,
    x_groq: ?struct { usage: ?Usage = null } = null,
    @"error": ?std.json.Value = null,
};

const Message = struct {
    role: []const u8,
    content: ?[]const u8 = null,
    tool_calls: ?[]const WireCall = null,
    tool_call_id: ?[]const u8 = null,

    const WireCall = struct {
        id: []const u8,
        type: []const u8 = "function",
        function: struct { name: []const u8, arguments: []const u8 },
    };
};

/// Decoder and dispatcher state for one model turn.
const Turn = struct {
    agent: *Agent,
    /// Lives until the end of `run`: transcript strings and tool outputs.
    arena: Allocator,
    /// Reset after each event.
    scratch: std.heap.ArenaAllocator,
    parser: provider_utils.EventSourceParser,
    calls: std.ArrayList(*Call) = .empty,
    text: std.ArrayList(u8) = .empty,
    finish: enum { none, stop, tool_calls, length, content_filter, other } = .none,
    status: u16 = 0,
    failure: ?anyerror = null,

    fn feed(self: *Turn, bytes: []const u8) void {
        // After a failure, or on an HTTP error, the body is drained but ignored.
        if (self.failure != null or self.status != 200) return;
        const began = self.agent.now();
        self.parser.feed(bytes, onEvent, self) catch |err| {
            if (self.failure == null) self.failure = err;
        };
        self.agent.metrics.decode_ns += self.agent.now() - began;
    }

    fn onEvent(ctx: ?*anyopaque, event: provider_utils.EventSourceParser.Event) void {
        const self: *Turn = @ptrCast(@alignCast(ctx.?));
        if (self.failure != null) return;
        self.apply(event.data) catch |err| {
            self.failure = err;
        };
    }

    fn apply(self: *Turn, data: []const u8) !void {
        defer _ = self.scratch.reset(.retain_capacity);
        const agent = self.agent;
        agent.metrics.events += 1;
        const event = std.json.parseFromSliceLeaky(Event, self.scratch.allocator(), data, .{
            .ignore_unknown_fields = true,
        }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidStreamEvent;
        if (event.@"error" != null) return error.ProviderStreamError;
        const groq_usage = if (event.x_groq) |x| x.usage else null;
        if (event.usage orelse groq_usage) |u| {
            agent.metrics.prompt_tokens += u.prompt_tokens;
            agent.metrics.completion_tokens += u.completion_tokens;
        }
        for (event.choices) |choice| {
            if (choice.index != 0) continue;
            if (choice.delta.content) |delta| if (delta.len > 0) {
                if (agent.metrics.first_text_ns == null) agent.metrics.first_text_ns = agent.elapsed();
                try self.text.appendSlice(self.arena, delta);
                if (agent.options.on_text) |f| f(agent.options.on_text_ctx, delta);
            };
            for (choice.delta.tool_calls orelse &.{}) |delta| {
                const call = try self.callAt(delta.index);
                if (delta.id) |id| if (call.id.len == 0) {
                    call.id = try self.arena.dupe(u8, id);
                };
                const function = delta.function orelse continue;
                if (function.name) |name| if (call.name.len == 0) {
                    call.name = try self.arena.dupe(u8, name);
                };
                if (function.arguments) |arguments| if (arguments.len > 0) {
                    // Bytes after the closing brace would race with a running
                    // tool; the scanner rejects all but whitespace, dropped here.
                    const was_closed = call.scanner.state == .closed;
                    try call.scanner.feed(arguments);
                    if (!was_closed) try call.arguments.appendSlice(self.arena, arguments);
                };
                if (agent.options.dispatch == .early) try self.start(call, .speculative);
            }
            if (choice.finish_reason) |reason| {
                self.finish = if (std.mem.eql(u8, reason, "stop"))
                    .stop
                else if (std.mem.eql(u8, reason, "tool_calls"))
                    .tool_calls
                else if (std.mem.eql(u8, reason, "length"))
                    .length
                else if (std.mem.eql(u8, reason, "content_filter"))
                    .content_filter
                else
                    .other;
            }
        }
    }

    fn callAt(self: *Turn, index: u32) !*Call {
        for (self.calls.items) |call| if (call.index == index) return call;
        if (self.calls.items.len >= self.agent.options.max_calls_per_turn) return error.TooManyToolCalls;
        const call = try self.arena.create(Call);
        call.* = .{ .index = index };
        try self.calls.append(self.arena, call);
        return call;
    }

    fn start(self: *Turn, call: *Call, when: enum { speculative, committed }) !void {
        if (call.started or call.scanner.state != .closed or call.id.len == 0) return;
        const agent = self.agent;
        const tool = for (agent.options.tools) |tool| {
            if (std.mem.eql(u8, tool.name, call.name)) break tool;
        } else {
            if (when == .speculative) return;
            call.started = true;
            call.failure = error.UnknownTool;
            return;
        };
        if (when == .speculative and tool.effect != .read_only) return;
        if (!try std.json.validate(self.scratch.allocator(), call.arguments.items)) return error.InvalidToolArguments;
        call.started = true;
        agent.metrics.tools_run += 1;
        if (agent.metrics.first_tool_ns == null) agent.metrics.first_tool_ns = agent.elapsed();
        // Tool results outlive the thread and are copied into the arena by the
        // caller, so the thread itself only touches the thread-safe allocator.
        call.thread = try std.Thread.spawn(.{}, Call.execute, .{ call, tool, agent.allocator });
    }

    fn deinit(self: *Turn) void {
        for (self.calls.items) |call| {
            call.join();
            if (call.failure == null) self.agent.allocator.free(call.output);
        }
        self.parser.deinit();
        self.scratch.deinit();
    }
};

pub const Agent = struct {
    /// Must be thread-safe: tools allocate from their own threads.
    allocator: Allocator,
    io: Io,
    options: Options,
    client: std.http.Client,
    metrics: Metrics = .{},
    epoch: i96 = 0,

    pub fn init(allocator: Allocator, io: Io, options: Options) Agent {
        return .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .client = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *Agent) void {
        self.client.deinit();
    }

    fn now(self: *Agent) u64 {
        return @intCast(Io.Timestamp.now(self.io, .awake).toNanoseconds() - self.epoch);
    }

    fn elapsed(self: *Agent) u64 {
        return self.now();
    }

    /// Runs model turns and tools until the model answers in text. Caller owns
    /// the returned text. No partial answer is ever reported as success.
    pub fn run(self: *Agent, prompt: []const u8) ![]u8 {
        self.metrics = .{};
        self.epoch = 0;
        self.epoch = Io.Timestamp.now(self.io, .awake).toNanoseconds();
        defer self.metrics.total_ns = self.elapsed();

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var messages: std.ArrayList(Message) = .empty;
        try messages.append(arena, .{ .role = "user", .content = prompt });

        while (self.metrics.turns < self.options.max_steps) {
            self.metrics.turns += 1;
            const body = try self.requestBody(arena, messages.items);

            var turn: Turn = .{
                .agent = self,
                .arena = arena,
                .scratch = .init(self.allocator),
                .parser = .initWithMaxBuffer(self.allocator, self.options.max_line_bytes),
            };
            defer turn.deinit();

            const sent = switch (self.options.transport) {
                .repo => self.sendRepo(arena, body, &turn),
                .warm => self.sendWarm(arena, body, &turn),
            };
            self.metrics.http_status = turn.status;
            try sent;
            if (turn.status != 200) return error.ApiStatus;
            if (turn.failure) |err| return err;
            switch (turn.finish) {
                .none => return error.IncompleteStream,
                .length => return error.OutputTruncated,
                .content_filter => return error.ContentFiltered,
                .other => return error.UnknownFinishReason,
                .stop, .tool_calls => {},
            }
            if (turn.calls.items.len == 0) return self.allocator.dupe(u8, turn.text.items);

            // The turn ended cleanly: validate all calls, then run the rest.
            for (turn.calls.items) |call| {
                if (call.scanner.state != .closed or call.id.len == 0) return error.InvalidToolArguments;
            }
            for (turn.calls.items) |call| try turn.start(call, .committed);

            const wire = try arena.alloc(Message.WireCall, turn.calls.items.len);
            for (wire, turn.calls.items) |*w, call| w.* = .{
                .id = call.id,
                .function = .{ .name = call.name, .arguments = call.arguments.items },
            };
            try messages.append(arena, .{
                .role = "assistant",
                .content = if (turn.text.items.len > 0) turn.text.items else null,
                .tool_calls = wire,
            });
            for (turn.calls.items) |call| {
                call.join();
                const output = if (call.failure) |err|
                    try std.fmt.allocPrint(arena, "{{\"error\":\"{s}\"}}", .{@errorName(err)})
                else
                    try arena.dupe(u8, call.output);
                try messages.append(arena, .{ .role = "tool", .content = output, .tool_call_id = call.id });
            }
        }
        return error.MaxStepsExceeded;
    }

    fn requestBody(self: *Agent, arena: Allocator, messages: []const Message) ![]u8 {
        const WireTool = struct {
            type: []const u8 = "function",
            function: struct { name: []const u8, description: []const u8, parameters: std.json.Value },
        };
        const tools = try arena.alloc(WireTool, self.options.tools.len);
        for (tools, self.options.tools) |*w, tool| w.* = .{ .function = .{
            .name = tool.name,
            .description = tool.description,
            .parameters = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool.parameters, .{}),
        } };
        return std.json.Stringify.valueAlloc(arena, .{
            .model = self.options.model,
            .stream = true,
            .messages = messages,
            .tools = if (tools.len > 0) tools else null,
        }, .{ .emit_null_optional_fields = false });
    }

    /// The conventional path: the repository's own streaming HTTP interface.
    fn sendRepo(self: *Agent, arena: Allocator, body: []const u8, turn: *Turn) !void {
        const Hooks = struct {
            fn headers(ctx: ?*anyopaque, status: u16, _: []const HttpClient.Header) void {
                const t: *Turn = @ptrCast(@alignCast(ctx.?));
                t.status = status;
            }
            fn chunk(ctx: ?*anyopaque, bytes: []const u8) void {
                const t: *Turn = @ptrCast(@alignCast(ctx.?));
                t.feed(bytes);
            }
            fn complete(_: ?*anyopaque) void {}
            fn fail(ctx: ?*anyopaque, _: HttpClient.HttpError) void {
                const t: *Turn = @ptrCast(@alignCast(ctx.?));
                if (t.failure == null) t.failure = error.TransportFailed;
            }
        };
        var std_client = provider_utils.http.std_client.StdHttpClient.initWithIo(self.allocator, self.io);
        defer std_client.deinit();
        std_client.asInterface().requestStreaming(.{
            .method = .POST,
            .url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{self.options.base_url}),
            .headers = &.{
                .{ .name = "Content-Type", .value = "application/json" },
                .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.options.api_key}) },
            },
            .body = body,
        }, arena, .{
            .on_headers = Hooks.headers,
            .on_chunk = Hooks.chunk,
            .on_complete = Hooks.complete,
            .on_error = Hooks.fail,
            .ctx = turn,
        });
        if (turn.status == 0) return turn.failure orelse error.TransportFailed;
    }

    /// The candidate path: reuse the pooled connection of the previous turn.
    fn sendWarm(self: *Agent, arena: Allocator, body: []u8, turn: *Turn) !void {
        const uri = try std.Uri.parse(try std.fmt.allocPrint(arena, "{s}/chat/completions", .{self.options.base_url}));
        const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.options.api_key});
        // A peer may drop an idle connection at any time. Retry only when a
        // reused connection died before producing a response head.
        var retried = false;
        while (true) {
            const reused = self.client.connection_pool.free_len > 0;
            var request = try self.client.request(.POST, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .content_type = .{ .override = "application/json" },
                    .authorization = .{ .override = auth },
                    .accept_encoding = .{ .override = "identity" },
                },
            });
            defer request.deinit();
            var response = open: {
                request.sendBodyComplete(body) catch |err| break :open err;
                break :open request.receiveHead(&.{});
            } catch |err| {
                request.connection.?.closing = true;
                if (!reused or retried) return err;
                retried = true;
                self.metrics.stale_retries += 1;
                continue;
            };
            turn.status = @backingInt(response.head.status);
            var buffer: [16 * 1024]u8 = undefined;
            const reader = response.reader(&buffer);
            // Read to the end of the body so the connection can be reused.
            while (true) {
                const bytes = reader.peekGreedy(1) catch |err| switch (err) {
                    error.EndOfStream => return,
                    error.ReadFailed => return error.TransportFailed,
                };
                turn.feed(bytes);
                reader.toss(bytes.len);
                if (turn.failure != null) {
                    request.connection.?.closing = true;
                    return;
                }
            }
        }
    }
};

test "ObjectScanner closes at the same byte for every split of the input" {
    const text = " {\"a\":\"}\\\"{\",\"b\":[{\"c\":1}],\"d\":\"\\\\\"} \n";
    const end = std.mem.lastIndexOfScalar(u8, text, '}').?;
    for (0..text.len + 1) |cut| {
        var s: ObjectScanner = .{};
        try s.feed(text[0..cut]);
        try std.testing.expectEqual(cut > end, s.state == .closed);
        try s.feed(text[cut..]);
        try std.testing.expect(s.state == .closed);
    }
}

test "ObjectScanner rejects non-objects and trailing data" {
    for ([_][]const u8{ "1", "[1]", "\"x\"", "{}x", "{}{}" }) |bad| {
        var s: ObjectScanner = .{};
        try std.testing.expectError(error.InvalidToolArguments, s.feed(bad));
    }
    var open: ObjectScanner = .{};
    try open.feed("{\"a\":{}");
    try std.testing.expect(open.state == .inside);
}

const TestTools = struct {
    var runs: std.atomic.Value(u32) = .init(0);

    fn echo(_: ?*anyopaque, allocator: Allocator, arguments: []const u8) anyerror![]const u8 {
        _ = runs.fetchAdd(1, .seq_cst);
        return allocator.dupe(u8, arguments);
    }

    const list = [_]Tool{
        .{ .name = "read", .description = "", .parameters = "{}", .effect = .read_only, .run = echo },
        .{ .name = "write", .description = "", .parameters = "{}", .run = echo },
    };
};

/// Feeds one SSE body to a Turn in fragments and reports what early dispatch ran.
fn testTurn(body: []const u8, step: usize) !struct { runs: u32, failure: ?anyerror, calls: usize } {
    TestTools.runs.store(0, .seq_cst);
    var agent = Agent.init(std.testing.allocator, std.testing.io, .{
        .base_url = "http://127.0.0.1",
        .model = "m",
        .api_key = "k",
        .tools = &TestTools.list,
    });
    defer agent.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var turn: Turn = .{
        .agent = &agent,
        .arena = arena.allocator(),
        .scratch = .init(std.testing.allocator),
        .parser = .initWithMaxBuffer(std.testing.allocator, 1 << 16),
        .status = 200,
    };
    defer turn.deinit();
    var i: usize = 0;
    while (i < body.len) : (i += step) turn.feed(body[i..@min(body.len, i + step)]);
    for (turn.calls.items) |call| call.join();
    return .{ .runs = TestTools.runs.load(.seq_cst), .failure = turn.failure, .calls = turn.calls.items.len };
}

test "early dispatch runs read-only tools once, for every fragment size" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"k\\\":\\\"\\u00e9}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"write\",\"arguments\":\"{}\"}}]}}]}\n\n";
    for (1..64) |step| {
        const r = try testTurn(body, step);
        try std.testing.expectEqual(@as(?anyerror, null), r.failure);
        try std.testing.expectEqual(@as(usize, 2), r.calls);
        // The side-effecting call must still be pending.
        try std.testing.expectEqual(@as(u32, 1), r.runs);
    }
}

test "invalid argument JSON and provider errors never start a tool" {
    const bad = try testTurn("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read\",\"arguments\":\"{oops}\"}}]}}]}\n\n", 7);
    try std.testing.expectEqual(@as(?anyerror, error.InvalidToolArguments), bad.failure);
    try std.testing.expectEqual(@as(u32, 0), bad.runs);
    const failed = try testTurn("data: {\"error\":{\"message\":\"x\"}}\n\n", 5);
    try std.testing.expectEqual(@as(?anyerror, error.ProviderStreamError), failed.failure);
}
