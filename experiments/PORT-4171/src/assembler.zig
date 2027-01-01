const std = @import("std");
const lm = @import("provider").language_model;

/// One decoded `chat.completion.chunk`. Slices are borrowed from the decoder and
/// are only valid while the event is being applied.
pub const Event = struct {
    id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    finish_reason: ?[]const u8 = null,
    tools: []const ToolFragment = &.{},
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    /// Set when the server reports a failure inside a 200 response.
    failure: ?[]const u8 = null,

    pub const ToolFragment = struct {
        index: ?u64 = null,
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,
    };
};

/// When a complete tool call is handed to the caller.
pub const Dispatch = enum {
    /// After the model has finished the whole message.
    at_finish,
    /// As soon as the call's JSON arguments are complete. The rest of the message
    /// can still fail afterwards, so use this for tools that are safe to run early.
    when_complete,
};

/// Turns decoded events into the SDK's stream parts. Shared by both decoders so a
/// comparison between them measures decoding only.
///
/// Exactly one of `on_complete` and `on_error` is called. Text slices are valid
/// during `on_part`; tool call slices are valid until `deinit`.
pub const Assembler = struct {
    allocator: std.mem.Allocator,
    out: lm.LanguageModelV3.StreamCallbacks,
    dispatch: Dispatch,
    tools: std.ArrayList(Tool) = .empty,
    block: enum { none, text, reasoning } = .none,
    sent_metadata: bool = false,
    finish_reason: ?lm.LanguageModelV3FinishReason = null,
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    closed: bool = false,

    const max_tools = 1024;

    const Tool = struct {
        index: u64,
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        args: std.ArrayList(u8) = .empty,
        scan: ObjectEnd = .{},
        started: bool = false,
        emitted: bool = false,
    };

    pub fn deinit(self: *Assembler) void {
        for (self.tools.items) |*t| {
            t.id.deinit(self.allocator);
            t.name.deinit(self.allocator);
            t.args.deinit(self.allocator);
        }
        self.tools.deinit(self.allocator);
    }

    fn part(self: *Assembler, p: lm.LanguageModelV3StreamPart) void {
        self.out.on_part(self.out.ctx, p);
    }

    pub fn fail(self: *Assembler, err: anyerror) void {
        if (self.closed) return;
        self.closed = true;
        self.out.on_error(self.out.ctx, err);
    }

    pub fn apply(self: *Assembler, e: Event) !void {
        if (self.closed) return;
        if (e.failure != null) return error.ApiCallError;
        if (!self.sent_metadata and (e.id != null or e.model != null)) {
            self.sent_metadata = true;
            self.part(.{ .response_metadata = .{ .id = e.id, .model_id = e.model } });
        }
        if (e.reasoning) |s| if (s.len > 0) {
            self.enter(.reasoning);
            self.part(.{ .reasoning_delta = .{ .id = "reasoning-0", .delta = s } });
        };
        if (e.content) |s| if (s.len > 0) {
            self.enter(.text);
            self.part(.{ .text_delta = .{ .id = "text-0", .delta = s } });
        };
        for (e.tools, 0..) |f, position| try self.applyTool(f, f.index orelse position);
        if (e.prompt_tokens) |n| self.prompt_tokens = n;
        if (e.completion_tokens) |n| self.completion_tokens = n;
        if (e.finish_reason) |s| self.finish_reason =
            if (std.mem.eql(u8, s, "tool_calls")) .tool_calls else if (std.mem.eql(u8, s, "content_filter")) .content_filter else lm.LanguageModelV3FinishReason.fromString(s);
    }

    fn enter(self: *Assembler, next: @FieldType(Assembler, "block")) void {
        if (self.block == next) return;
        switch (self.block) {
            .none => {},
            .text => self.part(.{ .text_end = .{ .id = "text-0" } }),
            .reasoning => self.part(.{ .reasoning_end = .{ .id = "reasoning-0" } }),
        }
        self.block = next;
        switch (next) {
            .none => {},
            .text => self.part(.{ .text_start = .{ .id = "text-0" } }),
            .reasoning => self.part(.{ .reasoning_start = .{ .id = "reasoning-0" } }),
        }
    }

    fn applyTool(self: *Assembler, f: Event.ToolFragment, index: u64) !void {
        const tool = for (self.tools.items) |*t| {
            if (t.index == index) break t;
        } else blk: {
            if (self.tools.items.len == max_tools) return error.InvalidToolCall;
            try self.tools.append(self.allocator, .{ .index = index });
            break :blk &self.tools.items[self.tools.items.len - 1];
        };
        // Identity is fixed by the first fragment that carries it.
        if (f.id) |s| if (tool.id.items.len == 0) try tool.id.appendSlice(self.allocator, s);
        if (f.name) |s| if (tool.name.items.len == 0) try tool.name.appendSlice(self.allocator, s);
        const args = f.arguments orelse "";
        if (tool.emitted) {
            // The call is already in the caller's hands and can no longer change.
            if (std.mem.trim(u8, args, " \t\r\n").len > 0) return error.InvalidToolCall;
            return;
        }
        try tool.args.appendSlice(self.allocator, args);
        const complete = tool.scan.push(args);

        if (tool.id.items.len == 0 or tool.name.items.len == 0) return;
        var delta = args;
        if (!tool.started) {
            tool.started = true;
            self.enter(.none);
            self.part(.{ .tool_input_start = .{ .id = tool.id.items, .tool_name = tool.name.items } });
            delta = tool.args.items;
        }
        if (delta.len > 0) self.part(.{ .tool_input_delta = .{ .id = tool.id.items, .delta = delta } });
        if (complete and self.dispatch == .when_complete) try self.emit(tool);
    }

    fn emit(self: *Assembler, tool: *Tool) !void {
        if (tool.args.items.len == 0) try tool.args.appendSlice(self.allocator, "{}");
        if (!tool.started or !try std.json.validate(self.allocator, tool.args.items)) return error.InvalidToolCall;
        tool.emitted = true;
        self.part(.{ .tool_input_end = .{ .id = tool.id.items } });
        self.part(.{ .tool_call = .{
            .tool_call_id = tool.id.items,
            .tool_name = tool.name.items,
            .input = tool.args.items,
        } });
    }

    /// Call at the end of the stream. A response without a finish reason was cut
    /// off and is reported as an error, never as a short success.
    pub fn finish(self: *Assembler) void {
        if (self.closed) return;
        const reason = self.finish_reason orelse return self.fail(error.IncompleteStream);
        self.enter(.none);
        // A length or filter stop can leave a call half written; do not run it.
        if (reason == .tool_calls or reason == .stop) for (self.tools.items) |*t| {
            if (!t.emitted) self.emit(t) catch |err| return self.fail(err);
        };
        self.part(.{ .finish = .{
            .finish_reason = reason,
            .usage = lm.LanguageModelV3Usage.initWithTotals(self.prompt_tokens, self.completion_tokens),
        } });
        self.closed = true;
        self.out.on_complete(self.out.ctx, null);
    }
};

/// Finds the closing brace of a JSON object that arrives in arbitrary pieces.
const ObjectEnd = struct {
    depth: usize = 0,
    in_string: bool = false,
    escaped: bool = false,
    complete: bool = false,

    fn push(self: *ObjectEnd, bytes: []const u8) bool {
        for (bytes) |c| {
            if (self.in_string) {
                if (self.escaped) self.escaped = false else switch (c) {
                    '\\' => self.escaped = true,
                    '"' => self.in_string = false,
                    else => {},
                }
            } else switch (c) {
                '"' => self.in_string = true,
                '{', '[' => self.depth += 1,
                '}', ']' => {
                    self.depth -|= 1;
                    if (self.depth == 0) self.complete = true;
                },
                else => {},
            }
        }
        return self.complete;
    }
};
