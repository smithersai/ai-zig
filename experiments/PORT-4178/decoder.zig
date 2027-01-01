//! Incremental decoder for OpenAI-style chat completion event streams.
//! Accepts bytes split at any position. Tool calls are held back until the
//! stream finishes, so a truncated stream can never expose half a tool call.
const std = @import("std");
const lm = @import("provider").language_model;

pub const Channel = enum(u1) { reasoning, text };

pub const ToolCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: std.ArrayList(u8) = .empty,
};

pub const Decoder = struct {
    /// Owns everything that must survive until the stream ends.
    keep: std.heap.ArenaAllocator,
    /// Reset after every event.
    scratch: std.heap.ArenaAllocator,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    done: bool = false,
    finish_reason: ?lm.LanguageModelV3FinishReason = null,
    usage: lm.LanguageModelV3Usage = lm.LanguageModelV3Usage.init(),
    id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    tools: std.ArrayList(ToolCall) = .empty,

    pub const max_event_bytes = 4 << 20;
    const max_tools = 128;

    pub fn init(gpa: std.mem.Allocator) Decoder {
        return .{ .keep = .init(gpa), .scratch = .init(gpa) };
    }

    pub fn deinit(self: *Decoder) void {
        self.scratch.deinit();
        self.keep.deinit();
    }

    /// `sink` needs `onText(Channel, []const u8) !void` and `onTool() !void`.
    pub fn feed(self: *Decoder, bytes: []const u8, sink: anytype) !void {
        const keep = self.keep.allocator();
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            try self.line.appendSlice(keep, rest[0..nl]);
            rest = rest[nl + 1 ..];
            var line: []const u8 = self.line.items;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            try self.takeLine(line, sink);
            self.line.clearRetainingCapacity();
            if (self.done) return;
        }
        try self.line.appendSlice(keep, rest);
        if (self.line.items.len + self.data.items.len > max_event_bytes) return error.EventTooLarge;
    }

    fn takeLine(self: *Decoder, line: []const u8, sink: anytype) !void {
        if (line.len == 0) {
            if (!self.has_data) return;
            defer {
                self.data.clearRetainingCapacity();
                self.has_data = false;
            }
            return self.takeEvent(self.data.items, sink);
        }
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const value = line["data:".len..];
        const keep = self.keep.allocator();
        if (self.has_data) try self.data.append(keep, '\n');
        self.has_data = true;
        try self.data.appendSlice(keep, if (value.len > 0 and value[0] == ' ') value[1..] else value);
    }

    const Event = struct {
        id: ?[]const u8 = null,
        model: ?[]const u8 = null,
        @"error": ?std.json.Value = null,
        choices: ?[]const struct {
            index: u32 = 0,
            finish_reason: ?[]const u8 = null,
            delta: ?struct {
                content: ?[]const u8 = null,
                reasoning: ?[]const u8 = null,
                reasoning_content: ?[]const u8 = null,
                tool_calls: ?[]const struct {
                    index: u32 = 0,
                    id: ?[]const u8 = null,
                    function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
                } = null,
            } = null,
        } = null,
        usage: ?struct { prompt_tokens: ?u64 = null, completion_tokens: ?u64 = null } = null,
    };

    fn takeEvent(self: *Decoder, data: []const u8, sink: anytype) !void {
        if (std.mem.eql(u8, data, "[DONE]")) {
            self.done = true;
            return;
        }
        defer _ = self.scratch.reset(.retain_capacity);
        const keep = self.keep.allocator();
        const event = std.json.parseFromSliceLeaky(Event, self.scratch.allocator(), data, .{
            .ignore_unknown_fields = true,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
        if (event.@"error" != null) return error.ProviderError;
        if (self.id == null) if (event.id) |s| {
            self.id = try keep.dupe(u8, s);
        };
        if (self.model == null) if (event.model) |s| {
            self.model = try keep.dupe(u8, s);
        };
        if (event.usage) |u| self.usage = lm.LanguageModelV3Usage.initWithTotals(u.prompt_tokens, u.completion_tokens);
        for (event.choices orelse &.{}) |choice| {
            if (choice.index != 0) continue;
            if (choice.delta) |delta| {
                if (delta.reasoning_content orelse delta.reasoning) |s| if (s.len > 0) try sink.onText(.reasoning, s);
                if (delta.content) |s| if (s.len > 0) try sink.onText(.text, s);
                for (delta.tool_calls orelse &.{}) |part| {
                    if (part.index >= max_tools) return error.InvalidResponse;
                    while (self.tools.items.len <= part.index) try self.tools.append(keep, .{});
                    const tool = &self.tools.items[part.index];
                    if (part.id) |s| if (s.len > 0 and tool.id.len == 0) {
                        tool.id = try keep.dupe(u8, s);
                    };
                    if (part.function) |f| {
                        if (f.name) |s| if (s.len > 0 and tool.name.len == 0) {
                            tool.name = try keep.dupe(u8, s);
                        };
                        if (f.arguments) |s| try tool.arguments.appendSlice(keep, s);
                    }
                    try sink.onTool();
                }
            }
            if (choice.finish_reason) |s| self.finish_reason = if (std.mem.eql(u8, s, "tool_calls"))
                .tool_calls
            else if (std.mem.eql(u8, s, "content_filter"))
                .content_filter
            else
                lm.LanguageModelV3FinishReason.fromString(s);
        }
    }
};
