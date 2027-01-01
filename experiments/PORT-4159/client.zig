//! Asks one question and prints the reply as it arrives.
//!
//!   client <base_url> <policy> [--quiet] [--max-tokens N] [--journal FILE]
//!
//! <policy> is none, restart, continue_prefix, or compat. compat is the only
//! route in the repository that reaches DeepSeek today: the generic
//! OpenAI-compatible adapter, which cannot stream.
//! With --journal, killing the program and running it again finishes the reply.
//! The last line on stderr is a JSON summary.
const std = @import("std");
const lm = @import("provider").language_model;
const utils = @import("provider-utils");
const compat = @import("openai-compatible");
const durable = @import("durable_chat.zig");

const View = struct {
    allocator: std.mem.Allocator,
    quiet: bool,
    journal: ?std.c.fd_t = null,
    started: i96,
    first_ms: ?f64 = null,
    reasoning: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(ToolCall) = .empty,
    withdrawn: usize = 0,
    finish: ?[]const u8 = null,
    output_tokens: ?u64 = null,
    err: ?[]const u8 = null,

    const ToolCall = struct { id: []const u8, name: []const u8, input: []const u8 };

    fn show(self: *View, comptime channel: enum { reasoning, text }, piece: []const u8) !void {
        if (self.first_ms == null) self.first_ms = millisSince(self.started);
        try @field(self, @tagName(channel)).appendSlice(self.allocator, piece);
        if (self.journal) |fd| {
            const line = try std.fmt.allocPrint(self.allocator, "{s}{f}\n", .{
                if (channel == .reasoning) "R" else "T", std.json.fmt(piece, .{}),
            });
            defer self.allocator.free(line);
            if (std.c.write(fd, line.ptr, line.len) != line.len) return error.JournalWriteFailed;
        }
        if (!self.quiet) _ = std.c.write(1, piece.ptr, piece.len);
    }

    fn addTool(self: *View, call: lm.LanguageModelV3ToolCall) !void {
        try self.tools.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, call.tool_call_id),
            .name = try self.allocator.dupe(u8, call.tool_name),
            .input = try self.allocator.dupe(u8, call.input),
        });
    }

    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self: *View = @ptrCast(@alignCast(ctx.?));
        self.take(part) catch |err| {
            self.err = @errorName(err);
        };
    }

    fn take(self: *View, part: lm.LanguageModelV3StreamPart) !void {
        switch (part) {
            .reasoning_delta => |d| try self.show(.reasoning, d.delta),
            .text_delta => |d| try self.show(.text, d.delta),
            .tool_call => |call| try self.addTool(call),
            .finish => |f| {
                self.finish = f.finish_reason.toString();
                self.output_tokens = f.usage.output_tokens.total;
            },
            else => {},
        }
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *View = @ptrCast(@alignCast(ctx.?));
        self.err = @errorName(err);
    }

    fn onComplete(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {}

    fn onWithdraw(ctx: ?*anyopaque, bytes: usize) void {
        const self: *View = @ptrCast(@alignCast(ctx.?));
        self.withdrawn += bytes;
        self.reasoning.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        if (!self.quiet) {
            const note = "\n[reply lost, starting again]\n";
            _ = std.c.write(1, note, note.len);
        }
    }

    fn onGenerated(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
        const self: *View = @ptrCast(@alignCast(ctx.?));
        self.takeWhole(result) catch |err| {
            self.err = @errorName(err);
        };
    }

    fn takeWhole(self: *View, result: lm.LanguageModelV3.GenerateResult) !void {
        const reply = switch (result) {
            .success => |s| s,
            .failure => |err| return err,
        };
        for (reply.content) |part| switch (part) {
            .text => |t| try self.show(.text, t.text),
            .reasoning => |r| try self.show(.reasoning, r.text),
            .tool_call => |call| try self.addTool(call),
            else => {},
        };
        self.finish = reply.finish_reason.toString();
        self.output_tokens = reply.usage.output_tokens.total;
    }
};

fn now() i96 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
}

fn millisSince(start: i96) f64 {
    return @as(f64, @floatFromInt(now() - start)) / std.time.ns_per_ms;
}

/// Rebuilds what the user had already seen. A half-written last line is ignored.
fn readJournal(arena: std.mem.Allocator, fd: std.c.fd_t) !durable.Saved {
    var bytes: std.ArrayList(u8) = .empty;
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buffer, buffer.len);
        if (n < 0) return error.JournalReadFailed;
        if (n == 0) break;
        try bytes.appendSlice(arena, buffer[0..@intCast(n)]);
    }
    var reasoning: std.ArrayList(u8) = .empty;
    var text: std.ArrayList(u8) = .empty;
    var deltas: u32 = 0;
    var rest: []const u8 = bytes.items;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |end| : (rest = rest[end + 1 ..]) {
        const line = rest[0..end];
        if (line.len == 0) continue;
        const piece = std.json.parseFromSliceLeaky([]const u8, arena, line[1..], .{}) catch continue;
        try (if (line[0] == 'R') &reasoning else &text).appendSlice(arena, piece);
        deltas += 1;
    }
    // Terminate a torn line so that the next record starts cleanly.
    if (rest.len > 0 and std.c.write(fd, "\n", 1) != 1) return error.JournalWriteFailed;
    return .{ .reasoning = reasoning.items, .text = text.items, .deltas = deltas };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.MissingArguments;

    var view: View = .{ .allocator = arena, .quiet = false, .started = now() };
    var saved: durable.Saved = .{};
    var max_tokens: ?u32 = null;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--quiet")) {
            view.quiet = true;
            continue;
        }
        if (i + 1 >= args.len) return error.MissingArguments;
        if (std.mem.eql(u8, args[i], "--max-tokens")) {
            max_tokens = try std.fmt.parseInt(u32, args[i + 1], 10);
        } else if (std.mem.eql(u8, args[i], "--journal")) {
            const fd = std.c.open(args[i + 1], .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true }, @as(c_uint, 0o600));
            if (fd < 0) return error.JournalOpenFailed;
            saved = try readJournal(arena, fd);
            try view.reasoning.appendSlice(arena, saved.reasoning);
            try view.text.appendSlice(arena, saved.text);
            view.journal = fd;
        } else return error.UnknownArgument;
        i += 1;
    }

    var http = utils.createStdHttpClient(init.gpa);
    defer http.deinit();
    const options: lm.LanguageModelV3CallOptions = .{
        .prompt = &.{.{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = "Replay the recorded reply." } }} } }},
        .max_output_tokens = max_tokens,
    };

    var report: durable.Report = .{ .attempts = 1 };
    if (std.mem.eql(u8, args[2], "compat")) {
        var model = compat.OpenAICompatibleChatLanguageModel.init(init.gpa, "deepseek-reasoner", .{
            .base_url = args[1],
            .http_client = http.asInterface(),
        });
        model.asLanguageModel().doGenerate(options, arena, View.onGenerated, &view);
    } else {
        var model = durable.DurableChatModel.init(init.gpa, "deepseek-reasoner", .{
            .http_client = http.asInterface(),
            .base_url = args[1],
            .policy = std.meta.stringToEnum(durable.Policy, args[2]) orelse return error.UnknownPolicy,
            .saved = saved,
            .on_withdraw = View.onWithdraw,
            .withdraw_ctx = &view,
        });
        model.asLanguageModel().doStream(options, arena, .{
            .on_part = View.onPart,
            .on_error = View.onError,
            .on_complete = View.onComplete,
            .ctx = &view,
        });
        report = model.report;
    }

    std.debug.print("{f}\n", .{std.json.fmt(.{
        .@"error" = view.err,
        .finish = view.finish,
        .ms = millisSince(view.started),
        .first_ms = view.first_ms,
        .attempts = report.attempts,
        .withdrawn_bytes = view.withdrawn,
        .output_tokens = view.output_tokens,
        .usage_estimated = report.usage_estimated,
        .reasoning = view.reasoning.items,
        .text = view.text.items,
        .tools = view.tools.items,
    }, .{})});
    if (view.err != null) std.process.exit(1);
}
