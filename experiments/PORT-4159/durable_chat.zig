//! Experimental DeepSeek chat model in which a reply outlives its connection.
//!
//! The reply is an append-only log. When a stream is cut, the log so far is sent
//! back as an assistant prefix (DeepSeek "chat prefix completion", beta) and the
//! next connection appends to it. Callers see one uninterrupted
//! `LanguageModelV3` stream. `Policy.restart` is the conventional comparison.
const std = @import("std");
const provider = @import("provider");
const utils = @import("provider-utils");
const lm = provider.language_model;
const HttpClient = utils.HttpClient;

pub const Policy = enum {
    /// One connection. A cut fails the reply.
    none,
    /// Throw the partial reply away and ask again.
    restart,
    /// Keep the partial reply and ask only for the rest.
    continue_prefix,
};

/// Text the user has already been shown, for example read back after a crash.
pub const Saved = struct {
    reasoning: []const u8 = "",
    text: []const u8 = "",
    /// Stream deltas behind the saved text; one delta was one token in the fixtures.
    deltas: u32 = 0,
};

pub const Settings = struct {
    http_client: HttpClient,
    /// Prefix completion is only served under `/beta`.
    base_url: []const u8 = "https://api.deepseek.com/beta",
    /// Null sends no Authorization header. The caller chooses where it comes from.
    api_key: ?[]const u8 = null,
    policy: Policy = .continue_prefix,
    max_attempts: u8 = 5,
    backoff_ms: u32 = 100,
    saved: Saved = .{},
    /// `restart` calls this when text already shown has to be withdrawn.
    on_withdraw: ?*const fn (ctx: ?*anyopaque, bytes: usize) void = null,
    withdraw_ctx: ?*anyopaque = null,
};

pub const Report = struct {
    attempts: u32 = 0,
    resumed: u32 = 0,
    /// Deltas received on every attempt, kept or not.
    deltas_received: u32 = 0,
    withdrawn_bytes: usize = 0,
    /// Usage of a repaired reply is partly estimated from delta counts.
    usage_estimated: bool = false,
};

/// Bytes compared to detect a server that ignored the prefix and began again.
const echo_window = 32;
const max_event_bytes = 1 << 20;

pub const DurableChatModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    settings: Settings,
    /// Describes the most recent call.
    report: Report = .{},

    pub fn init(allocator: std.mem.Allocator, model_id: []const u8, settings: Settings) Self {
        return .{ .allocator = allocator, .model_id = model_id, .settings = settings };
    }

    pub fn getProvider(_: *const Self) []const u8 {
        return "deepseek.chat";
    }

    pub fn getModelId(self: *const Self) []const u8 {
        return self.model_id;
    }

    pub fn getSupportedUrls(
        _: *const Self,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
    }

    pub fn asLanguageModel(self: *Self) lm.LanguageModelV3 {
        return lm.asLanguageModel(Self, self);
    }

    /// Emits exactly one of `on_error` or `on_complete`. Slices passed to
    /// `on_part` are valid only during the call.
    pub fn doStream(
        self: *Self,
        options: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        self.report = .{};
        var reply = Reply.init(self, callbacks, options.max_output_tokens);
        defer reply.deinit();
        self.run(options, &reply) catch |err| {
            callbacks.on_error(callbacks.ctx, err);
            return;
        };
        callbacks.on_complete(callbacks.ctx, null);
    }

    /// Caller owns the returned content through `allocator`.
    pub fn doGenerate(
        self: *Self,
        options: lm.LanguageModelV3CallOptions,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        self.report = .{};
        const quiet: lm.LanguageModelV3.StreamCallbacks = .{
            .on_part = struct {
                fn f(_: ?*anyopaque, _: lm.LanguageModelV3StreamPart) void {}
            }.f,
            .on_error = struct {
                fn f(_: ?*anyopaque, _: anyerror) void {}
            }.f,
            .on_complete = struct {
                fn f(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {}
            }.f,
        };
        var reply = Reply.init(self, quiet, options.max_output_tokens);
        defer reply.deinit();
        const result = self.generate(options, &reply, allocator) catch |err| {
            callback(ctx, .{ .failure = err });
            return;
        };
        callback(ctx, .{ .success = result });
    }

    fn generate(
        self: *Self,
        options: lm.LanguageModelV3CallOptions,
        reply: *Reply,
        allocator: std.mem.Allocator,
    ) !lm.LanguageModelV3.GenerateSuccess {
        try self.run(options, reply);
        var content: std.ArrayList(lm.LanguageModelV3Content) = .empty;
        errdefer {
            for (content.items) |*part| part.deinit(allocator);
            content.deinit(allocator);
        }
        try content.ensureTotalCapacity(allocator, reply.tools.items.len + 2);
        if (reply.reasoning.items.len > 0)
            content.appendAssumeCapacity(lm.reasoningContent(try allocator.dupe(u8, reply.reasoning.items)));
        if (reply.text.items.len > 0)
            content.appendAssumeCapacity(lm.textContent(try allocator.dupe(u8, reply.text.items)));
        for (reply.tools.items) |tool| {
            const id = try allocator.dupe(u8, tool.id.items);
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, tool.name.items);
            errdefer allocator.free(name);
            content.appendAssumeCapacity(lm.toolCallContent(id, name, try allocator.dupe(u8, tool.args.items)));
        }
        return .{
            .content = try content.toOwnedSlice(allocator),
            .finish_reason = reply.finish.?,
            .usage = reply.totalUsage(),
        };
    }

    fn run(self: *Self, options: lm.LanguageModelV3CallOptions, reply: *Reply) !void {
        try reply.load(self.settings.saved);
        reply.callbacks.on_part(reply.callbacks.ctx, .{ .stream_start = .{ .warnings = &.{} } });

        while (true) {
            if (reply.tokenBudgetSpent()) {
                reply.finish = .length;
                break;
            }
            self.report.attempts += 1;
            if (reply.kept > 0) self.report.resumed += 1;
            try self.attempt(options, reply);
            if (reply.fatal) |err| return err;
            if (reply.finish != null) break;

            if (self.settings.policy == .none or self.report.attempts >= self.settings.max_attempts)
                return error.StreamInterrupted;
            try reply.prepareNextAttempt();
            const doublings: u5 = @intCast(@min(self.report.attempts - 1, 6));
            sleepMs(@as(u64, self.settings.backoff_ms) << doublings);
        }
        reply.close();
    }

    fn attempt(self: *Self, options: lm.LanguageModelV3CallOptions, reply: *Reply) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const body = try buildBody(arena, self.model_id, options, reply);
        const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{self.settings.base_url});

        var headers: std.ArrayList(HttpClient.Header) = .empty;
        try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });
        if (self.settings.api_key) |key|
            try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) });
        if (options.headers) |extra| {
            var it = extra.iterator();
            while (it.next()) |entry| try headers.append(arena, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
        }

        reply.parser.reset();
        reply.status = 200;
        self.settings.http_client.requestStreaming(.{
            .method = .POST,
            .url = url,
            .headers = headers.items,
            .body = body,
        }, arena, .{
            .on_headers = Reply.onHeaders,
            .on_chunk = Reply.onChunk,
            .on_complete = Reply.onEnd,
            .on_error = Reply.onTransportError,
            .ctx = reply,
        });
        // An unfinished echo comparison is ordinary text that happened to be short.
        if (reply.fatal == null) try reply.releaseHeld();
    }
};

const ToolBuffer = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,

    fn deinit(self: *ToolBuffer, allocator: std.mem.Allocator) void {
        self.id.deinit(allocator);
        self.name.deinit(allocator);
        self.args.deinit(allocator);
    }
};

const Channel = enum { reasoning, text };

const WireUsage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    prompt_cache_hit_tokens: ?u64 = null,
    prompt_cache_miss_tokens: ?u64 = null,
    completion_tokens_details: ?struct { reasoning_tokens: ?u64 = null } = null,
};

const WireEvent = struct {
    choices: []const struct {
        delta: struct {
            content: ?[]const u8 = null,
            reasoning_content: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                index: usize = 0,
                id: ?[]const u8 = null,
                function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
            } = null,
        } = .{},
        finish_reason: ?[]const u8 = null,
    } = &.{},
    usage: ?WireUsage = null,
};

const Reply = struct {
    model: *DurableChatModel,
    allocator: std.mem.Allocator,
    callbacks: lm.LanguageModelV3.StreamCallbacks,
    parser: utils.EventSourceParser,
    max_tokens: ?u32,

    reasoning: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(ToolBuffer) = .empty,
    /// Deltas that built `reasoning` and `text`.
    kept: u32 = 0,
    kept_reasoning: u32 = 0,
    /// Value of `kept` when the current request was sent.
    kept_before: u32 = 0,
    kept_reasoning_before: u32 = 0,

    open: ?Channel = null,
    status: u16 = 200,
    finish: ?lm.LanguageModelV3FinishReason = null,
    usage: ?WireUsage = null,
    fatal: ?anyerror = null,

    checking_echo: bool = false,
    held: std.ArrayList(u8) = .empty,
    held_channel: Channel = .reasoning,
    held_deltas: u32 = 0,

    fn init(model: *DurableChatModel, callbacks: lm.LanguageModelV3.StreamCallbacks, max_tokens: ?u32) Reply {
        return .{
            .model = model,
            .allocator = model.allocator,
            .callbacks = callbacks,
            .parser = utils.EventSourceParser.initWithMaxBuffer(model.allocator, max_event_bytes),
            .max_tokens = max_tokens,
        };
    }

    fn deinit(self: *Reply) void {
        self.dropTools();
        self.tools.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
        self.text.deinit(self.allocator);
        self.held.deinit(self.allocator);
        self.parser.deinit();
    }

    fn load(self: *Reply, saved: Saved) !void {
        if (saved.reasoning.len + saved.text.len == 0) return;
        try self.reasoning.appendSlice(self.allocator, saved.reasoning);
        try self.text.appendSlice(self.allocator, saved.text);
        self.kept = @max(saved.deltas, 1);
        self.beginResume();
    }

    fn beginResume(self: *Reply) void {
        self.kept_before = self.kept;
        self.kept_reasoning_before = self.kept_reasoning;
        self.checking_echo = self.kept > 0;
        if (self.kept > 0) self.model.report.usage_estimated = true;
    }

    fn prepareNextAttempt(self: *Reply) !void {
        // Half a tool call is never shown or kept, so it can never run twice.
        self.dropTools();
        self.usage = null;
        if (self.model.settings.policy == .restart) {
            const shown = self.reasoning.items.len + self.text.items.len;
            self.closeBlock();
            self.model.report.withdrawn_bytes += shown;
            if (shown > 0) if (self.model.settings.on_withdraw) |f| f(self.model.settings.withdraw_ctx, shown);
            self.reasoning.clearRetainingCapacity();
            self.text.clearRetainingCapacity();
            self.kept = 0;
            self.kept_reasoning = 0;
        }
        self.beginResume();
    }

    fn dropTools(self: *Reply) void {
        for (self.tools.items) |*tool| tool.deinit(self.allocator);
        self.tools.clearRetainingCapacity();
    }

    fn tokenBudgetSpent(self: *const Reply) bool {
        const max = self.max_tokens orelse return false;
        return self.kept > 0 and self.kept >= max;
    }

    fn cast(ctx: ?*anyopaque) *Reply {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn onHeaders(ctx: ?*anyopaque, status: u16, _: []const HttpClient.Header) void {
        const self = cast(ctx);
        self.status = status;
        switch (status) {
            200...299 => {},
            408, 429, 500...599 => {},
            else => self.fatal = error.RequestRejected,
        }
    }

    // The transport cannot be told to stop, so a failed reply ignores later data.
    fn onChunk(ctx: ?*anyopaque, chunk: []const u8) void {
        const self = cast(ctx);
        if (self.fatal != null or self.status >= 300) return;
        self.parser.feed(chunk, onEvent, self) catch |err| {
            self.fatal = err;
        };
    }

    // A clean end without a finish_reason is a truncated reply, not a finished one.
    fn onEnd(_: ?*anyopaque) void {}

    // Every transport failure leaves `finish` null, which `run` treats as a cut.
    fn onTransportError(_: ?*anyopaque, _: HttpClient.HttpError) void {}

    fn onEvent(ctx: ?*anyopaque, event: utils.EventSourceParser.Event) void {
        const self = cast(ctx);
        if (self.fatal != null or self.finish != null) return;
        self.accept(event.data) catch |err| {
            self.fatal = err;
        };
    }

    fn accept(self: *Reply, data: []const u8) !void {
        const parsed = std.json.parseFromSlice(WireEvent, self.allocator, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidStreamEvent,
        };
        defer parsed.deinit();
        const event = parsed.value;
        if (event.usage) |usage| self.usage = usage;
        if (event.choices.len == 0) return;
        const choice = event.choices[0];

        if (choice.delta.reasoning_content) |piece| try self.receive(.reasoning, piece);
        if (choice.delta.content) |piece| try self.receive(.text, piece);
        if (choice.delta.tool_calls) |calls| {
            try self.releaseHeld();
            for (calls) |call| {
                if (call.index > self.tools.items.len) return error.InvalidStreamEvent;
                if (call.index == self.tools.items.len) try self.tools.append(self.allocator, .{});
                const tool = &self.tools.items[call.index];
                if (call.id) |id| try tool.id.appendSlice(self.allocator, id);
                if (call.function) |function| {
                    if (function.name) |name| try tool.name.appendSlice(self.allocator, name);
                    if (function.arguments) |args| try tool.args.appendSlice(self.allocator, args);
                }
            }
            self.model.report.deltas_received += 1;
        }
        if (choice.finish_reason) |reason| {
            try self.releaseHeld();
            // DeepSeek ends a stream this way when it runs out of capacity mid-reply.
            if (!std.mem.eql(u8, reason, "insufficient_system_resource")) self.finish = mapFinish(reason);
        }
    }

    fn receive(self: *Reply, channel: Channel, piece: []const u8) !void {
        if (piece.len == 0) return;
        self.model.report.deltas_received += 1;
        if (!self.checking_echo) return self.append(channel, piece, 1);

        // Reasoning cannot follow an answer, so the server has started over.
        if (channel == .reasoning and self.text.items.len > 0) return error.PrefixIgnored;
        const shown = if (channel == .reasoning) self.reasoning.items else self.text.items;
        if (self.held.items.len > 0 and channel != self.held_channel) {
            try self.releaseHeld();
            return self.append(channel, piece, 1);
        }
        try self.held.appendSlice(self.allocator, piece);
        self.held_channel = channel;
        self.held_deltas += 1;
        const n = @min(self.held.items.len, @min(shown.len, echo_window));
        if (shown.len < echo_window or !std.mem.eql(u8, self.held.items[0..n], shown[0..n])) return self.releaseHeld();
        if (n == echo_window) return error.PrefixIgnored;
    }

    fn releaseHeld(self: *Reply) !void {
        self.checking_echo = false;
        if (self.held.items.len == 0) return;
        try self.append(self.held_channel, self.held.items, self.held_deltas);
        self.held.clearRetainingCapacity();
        self.held_deltas = 0;
    }

    fn append(self: *Reply, channel: Channel, piece: []const u8, deltas: u32) !void {
        const log = if (channel == .reasoning) &self.reasoning else &self.text;
        try log.appendSlice(self.allocator, piece);
        self.kept += deltas;
        if (channel == .reasoning) self.kept_reasoning += deltas;

        if (self.open != channel) {
            self.closeBlock();
            self.open = channel;
            self.emit(if (channel == .reasoning) .{ .reasoning_start = .{ .id = "reasoning" } } else .{ .text_start = .{ .id = "text" } });
        }
        self.emit(if (channel == .reasoning)
            .{ .reasoning_delta = .{ .id = "reasoning", .delta = piece } }
        else
            .{ .text_delta = .{ .id = "text", .delta = piece } });
    }

    fn closeBlock(self: *Reply) void {
        const channel = self.open orelse return;
        self.open = null;
        self.emit(if (channel == .reasoning) .{ .reasoning_end = .{ .id = "reasoning" } } else .{ .text_end = .{ .id = "text" } });
    }

    fn close(self: *Reply) void {
        self.closeBlock();
        for (self.tools.items) |tool| self.emit(.{ .tool_call = lm.LanguageModelV3ToolCall.init(tool.id.items, tool.name.items, tool.args.items) });
        self.emit(.{ .finish = .{ .finish_reason = self.finish.?, .usage = self.totalUsage() } });
    }

    fn emit(self: *Reply, part: lm.LanguageModelV3StreamPart) void {
        self.callbacks.on_part(self.callbacks.ctx, part);
    }

    /// The server only counts the last request. Earlier output is added back
    /// from delta counts, and discarded restart output is not included.
    fn totalUsage(self: *const Reply) lm.LanguageModelV3Usage {
        const last = self.usage orelse WireUsage{};
        const reasoning = if (last.completion_tokens_details) |d| d.reasoning_tokens else null;
        return .{
            .input_tokens = .{
                .total = last.prompt_tokens,
                .no_cache = last.prompt_cache_miss_tokens,
                .cache_read = last.prompt_cache_hit_tokens,
            },
            .output_tokens = .{
                .total = if (last.completion_tokens) |n| n + self.kept_before else null,
                .reasoning = if (reasoning) |n| n + self.kept_reasoning_before else null,
            },
        };
    }
};

fn mapFinish(reason: []const u8) lm.LanguageModelV3FinishReason {
    const names = .{ .{ "stop", .stop }, .{ "length", .length }, .{ "tool_calls", .tool_calls }, .{ "content_filter", .content_filter } };
    inline for (names) |pair| if (std.mem.eql(u8, reason, pair[0])) return pair[1];
    return .other;
}

fn sleepMs(ms: u64) void {
    const wait: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&wait, null);
}

const JsonObject = std.json.ObjectMap;

fn buildBody(arena: std.mem.Allocator, model_id: []const u8, options: lm.LanguageModelV3CallOptions, reply: *const Reply) ![]const u8 {
    var messages = std.json.Array.init(arena);
    for (options.prompt) |message| switch (message.content) {
        .system => |text| try messages.append(try textMessage(arena, "system", text)),
        .user => |parts| {
            var text: std.ArrayList(u8) = .empty;
            for (parts) |part| switch (part) {
                .text => |t| try text.appendSlice(arena, t.text),
                else => return error.UnsupportedPromptPart,
            };
            try messages.append(try textMessage(arena, "user", text.items));
        },
        .assistant => |parts| {
            var text: std.ArrayList(u8) = .empty;
            var calls = std.json.Array.init(arena);
            for (parts) |part| switch (part) {
                .text => |t| try text.appendSlice(arena, t.text),
                // DeepSeek does not take earlier turns' reasoning back.
                .reasoning => {},
                .tool_call => |call| {
                    var function: JsonObject = .empty;
                    try function.put(arena, "name", .{ .string = call.tool_name });
                    try function.put(arena, "arguments", .{ .string = try call.input.stringify(arena) });
                    var item: JsonObject = .empty;
                    try item.put(arena, "id", .{ .string = call.tool_call_id });
                    try item.put(arena, "type", .{ .string = "function" });
                    try item.put(arena, "function", .{ .object = function });
                    try calls.append(.{ .object = item });
                },
                else => return error.UnsupportedPromptPart,
            };
            var item = try textMessage(arena, "assistant", text.items);
            if (calls.items.len > 0) try item.object.put(arena, "tool_calls", .{ .array = calls });
            try messages.append(item);
        },
        .tool => |results| for (results) |result| {
            const output = switch (result.output) {
                .text => |t| t.value,
                .error_text => |e| e.value,
                .json => |j| try j.value.stringify(arena),
                .error_json => |e| try e.value.stringify(arena),
                .execution_denied => |d| d.reason orelse "Execution denied",
                .content => return error.UnsupportedPromptPart,
            };
            var item = try textMessage(arena, "tool", output);
            try item.object.put(arena, "tool_call_id", .{ .string = result.tool_call_id });
            try messages.append(item);
        },
    };

    if (reply.kept > 0) {
        var item = try textMessage(arena, "assistant", reply.text.items);
        try item.object.put(arena, "prefix", .{ .bool = true });
        if (reply.reasoning.items.len > 0)
            try item.object.put(arena, "reasoning_content", .{ .string = reply.reasoning.items });
        try messages.append(item);
    }

    var body: JsonObject = .empty;
    try body.put(arena, "model", .{ .string = model_id });
    try body.put(arena, "messages", .{ .array = messages });
    try body.put(arena, "stream", .{ .bool = true });
    if (options.max_output_tokens) |max| try body.put(arena, "max_tokens", .{ .integer = max - reply.kept });
    if (options.temperature) |t| try body.put(arena, "temperature", .{ .float = t });
    if (options.top_p) |p| try body.put(arena, "top_p", .{ .float = p });
    if (options.stop_sequences) |stops| {
        var list = std.json.Array.init(arena);
        for (stops) |stop| try list.append(.{ .string = stop });
        try body.put(arena, "stop", .{ .array = list });
    }
    if (options.tools) |tools| {
        var list = std.json.Array.init(arena);
        for (tools) |tool| switch (tool) {
            .function => |f| {
                var function: JsonObject = .empty;
                try function.put(arena, "name", .{ .string = f.name });
                if (f.description) |d| try function.put(arena, "description", .{ .string = d });
                try function.put(arena, "parameters", try f.input_schema.toStdJson(arena));
                var item: JsonObject = .empty;
                try item.put(arena, "type", .{ .string = "function" });
                try item.put(arena, "function", .{ .object = function });
                try list.append(.{ .object = item });
            },
            .provider => return error.UnsupportedTool,
        };
        try body.put(arena, "tools", .{ .array = list });
    }
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = body }, .{});
}

fn textMessage(arena: std.mem.Allocator, role: []const u8, text: []const u8) !std.json.Value {
    var item: JsonObject = .empty;
    try item.put(arena, "role", .{ .string = role });
    try item.put(arena, "content", .{ .string = text });
    return .{ .object = item };
}
