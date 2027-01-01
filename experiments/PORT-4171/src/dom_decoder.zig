const std = @import("std");
const utils = @import("provider-utils");
const Assembler = @import("assembler.zig").Assembler;
const Event = @import("assembler.zig").Event;

/// The best version of streaming on the SDK's current building blocks: its
/// `EventSourceParser` for framing and `std.json` for every event.
pub const DomDecoder = struct {
    allocator: std.mem.Allocator,
    sink: *Assembler,
    sse: utils.EventSourceParser,
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,

    const Chunk = struct {
        id: ?[]const u8 = null,
        model: ?[]const u8 = null,
        choices: ?[]const struct {
            index: ?u64 = null,
            finish_reason: ?[]const u8 = null,
            delta: ?struct {
                content: ?[]const u8 = null,
                reasoning_content: ?[]const u8 = null,
                tool_calls: ?[]const struct {
                    index: ?u64 = null,
                    id: ?[]const u8 = null,
                    function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
                } = null,
            } = null,
        } = null,
        usage: ?struct { prompt_tokens: ?u64 = null, completion_tokens: ?u64 = null } = null,
        @"error": ?std.json.Value = null,
    };

    pub fn init(allocator: std.mem.Allocator, sink: *Assembler) DomDecoder {
        return .{
            .allocator = allocator,
            .sink = sink,
            .sse = .initWithMaxBuffer(allocator, 16 << 20),
            .arena = .init(allocator),
        };
    }

    pub fn deinit(self: *DomDecoder) void {
        self.sse.deinit();
        self.arena.deinit();
    }

    pub fn feed(self: *DomDecoder, bytes: []const u8) !void {
        try self.sse.feed(bytes, onEvent, self);
        if (self.failure) |err| return err;
    }

    fn onEvent(ctx: ?*anyopaque, event: utils.EventSourceParser.Event) void {
        const self: *DomDecoder = @ptrCast(@alignCast(ctx.?));
        if (self.failure != null) return;
        self.decode(event.data) catch |err| {
            self.failure = err;
        };
    }

    fn decode(self: *DomDecoder, data: []const u8) !void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const chunk = std.json.parseFromSliceLeaky(Chunk, a, data, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .use_last,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
        var e: Event = .{ .id = chunk.id, .model = chunk.model };
        if (chunk.usage) |u| {
            e.prompt_tokens = u.prompt_tokens;
            e.completion_tokens = u.completion_tokens;
        }
        if (chunk.@"error") |v| if (v != .null) {
            e.failure = "";
        };
        for (chunk.choices orelse &.{}) |choice| {
            if ((choice.index orelse 0) != 0) continue;
            e.finish_reason = choice.finish_reason;
            const delta = choice.delta orelse break;
            e.content = delta.content;
            e.reasoning = delta.reasoning_content;
            const calls = delta.tool_calls orelse break;
            const tools = try a.alloc(Event.ToolFragment, calls.len);
            for (calls, tools) |c, *t| t.* = .{
                .index = c.index,
                .id = c.id,
                .name = if (c.function) |f| f.name else null,
                .arguments = if (c.function) |f| f.arguments else null,
            };
            e.tools = tools;
            break;
        }
        try self.sink.apply(e);
    }
};
