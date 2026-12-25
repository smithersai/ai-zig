//! Runs one agent task per iteration and prints one JSON line for each.
//! usage: agent_bench <mode> <base_url> <scenario> <iterations>
//! modes: groq    packages/groq as shipped
//!        compat  the shipped OpenAI-compatible adapter pointed at the same URL
//!        base    streaming, repo transport, tools after the turn (best current-stack design)
//!        warm    base + connection reuse only
//!        early   base + early dispatch only
//!        engine  both

const std = @import("std");
const lm = @import("provider").language_model;
const JsonValue = @import("provider").json_value.JsonValue;
const provider_utils = @import("provider-utils");
const groq = @import("groq");
const compatible = @import("openai-compatible");
const engine = @import("engine.zig");
const Allocator = std.mem.Allocator;

const prompt = "Collect every reading, then report.";
const schema =
    \\{"type":"object","properties":{"key":{"type":"string"},"ms":{"type":"integer"},"pad":{"type":"string"}},"required":["key","ms"]}
;

/// Stand-in for real tools: takes as long as the scenario says.
const Tools = struct {
    io: std.Io,
    reads: std.atomic.Value(u32) = .init(0),
    writes: std.atomic.Value(u32) = .init(0),

    const Args = struct { key: []const u8, ms: i64 = 0 };

    fn perform(self: *Tools, allocator: Allocator, arguments: []const u8, counter: *std.atomic.Value(u32)) ![]const u8 {
        const parsed = try std.json.parseFromSlice(Args, allocator, arguments, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        _ = counter.fetchAdd(1, .seq_cst);
        try std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(parsed.value.ms) }, self.io);
        return std.fmt.allocPrint(allocator, "value:{s}", .{parsed.value.key});
    }

    fn lookup(ctx: ?*anyopaque, allocator: Allocator, arguments: []const u8) anyerror![]const u8 {
        const self: *Tools = @ptrCast(@alignCast(ctx.?));
        return self.perform(allocator, arguments, &self.reads);
    }

    fn commit(ctx: ?*anyopaque, allocator: Allocator, arguments: []const u8) anyerror![]const u8 {
        const self: *Tools = @ptrCast(@alignCast(ctx.?));
        return self.perform(allocator, arguments, &self.writes);
    }
};

const Outcome = struct { text: []const u8 = "", err: ?anyerror = null };

const Capture = struct {
    result: ?lm.LanguageModelV3.GenerateResult = null,
    fn receive(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        self.result = result;
    }
};

/// Drives a non-streaming adapter through the same tool loop. Tools of one turn
/// run in parallel here too, so the comparison is not about threading.
fn generateLoop(model: anytype, arena: Allocator, shared: Allocator, tools: []const engine.Tool, turns: *usize) !Outcome {
    var definitions: std.ArrayList(@typeInfo(@typeInfo(@FieldType(lm.LanguageModelV3CallOptions, "tools")).optional.child).pointer.child) = .empty;
    for (tools) |tool| try definitions.append(arena, .{ .function = .{
        .name = tool.name,
        .description = tool.description,
        .input_schema = try JsonValue.parse(arena, tool.parameters),
    } });
    var messages: std.ArrayList(lm.LanguageModelV3Message) = .empty;
    const user = [_]lm.language_model_v3_prompt.UserPart{.{ .text = .{ .text = prompt } }};
    try messages.append(arena, .{ .role = .user, .content = .{ .user = &user } });
    while (turns.* < 16) {
        turns.* += 1;
        var capture: Capture = .{};
        model.doGenerate(.{ .prompt = messages.items, .tools = definitions.items }, arena, Capture.receive, &capture);
        const success = switch (capture.result orelse return error.NoCallback) {
            .success => |s| s,
            .failure => |err| return err,
        };
        const Job = struct {
            tool: engine.Tool,
            input: []const u8,
            allocator: Allocator,
            output: []const u8 = "",
            fn run(job: *@This()) void {
                job.output = job.tool.run(job.tool.ctx, job.allocator, job.input) catch "failed";
            }
        };
        var assistant: std.ArrayList(lm.language_model_v3_prompt.AssistantPart) = .empty;
        var jobs: std.ArrayList(*Job) = .empty;
        var threads: std.ArrayList(std.Thread) = .empty;
        var results: std.ArrayList(lm.language_model_v3_prompt.ToolResultPart) = .empty;
        var text: []const u8 = "";
        for (success.content) |part| switch (part) {
            .text => |t| text = t.text,
            .tool_call => |call| {
                try assistant.append(arena, .{ .tool_call = .{
                    .tool_call_id = call.tool_call_id,
                    .tool_name = call.tool_name,
                    .input = try JsonValue.parse(arena, call.input),
                } });
                const tool = for (tools) |tool| {
                    if (std.mem.eql(u8, tool.name, call.tool_name)) break tool;
                } else return error.UnknownTool;
                const job = try arena.create(Job);
                job.* = .{ .tool = tool, .input = call.input, .allocator = shared };
                try jobs.append(arena, job);
                try threads.append(arena, try std.Thread.spawn(.{}, Job.run, .{job}));
                try results.append(arena, .{ .tool_call_id = call.tool_call_id, .tool_name = call.tool_name, .output = undefined });
            },
            else => {},
        };
        if (jobs.items.len == 0) return .{ .text = text };
        for (threads.items, jobs.items, results.items) |thread, job, *result| {
            thread.join();
            result.output = .{ .text = .{ .value = job.output } };
        }
        try messages.append(arena, .{ .role = .assistant, .content = .{ .assistant = assistant.items } });
        try messages.append(arena, .{ .role = .tool, .content = .{ .tool = results.items } });
    }
    return error.MaxStepsExceeded;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.Usage;
    const mode, const base_url, const scenario = .{ args[1], args[2], args[3] };
    const iterations = try std.fmt.parseInt(usize, args[4], 10);

    var state: Tools = .{ .io = init.io };
    const tools = [_]engine.Tool{
        .{ .name = "lookup", .description = "Read one value", .parameters = schema, .effect = .read_only, .ctx = &state, .run = Tools.lookup },
        .{ .name = "commit", .description = "Write one value", .parameters = schema, .effect = .side_effect, .ctx = &state, .run = Tools.commit },
    };
    var http = provider_utils.http.std_client.StdHttpClient.initWithIo(init.gpa, init.io);

    for (0..iterations) |_| {
        var arena_state = std.heap.ArenaAllocator.init(init.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        state.reads.store(0, .seq_cst);
        state.writes.store(0, .seq_cst);
        var metrics: engine.Metrics = .{};
        const start = std.Io.Timestamp.now(init.io, .awake);

        const outcome: Outcome = if (std.mem.eql(u8, mode, "groq")) shipped: {
            var provider = groq.createGroqWithSettings(init.gpa, .{
                .base_url = base_url,
                .api_key = "synthetic",
                .http_client = http.asInterface(),
            });
            defer provider.deinit();
            var model = provider.languageModel(scenario);
            break :shipped generateLoop(&model, arena, init.gpa, &tools, &metrics.turns) catch |err| .{ .err = err };
        } else if (std.mem.eql(u8, mode, "compat")) shipped: {
            var model = compatible.OpenAICompatibleChatLanguageModel.init(init.gpa, scenario, .{
                .base_url = base_url,
                .http_client = http.asInterface(),
            });
            break :shipped generateLoop(&model, arena, init.gpa, &tools, &metrics.turns) catch |err| .{ .err = err };
        } else streamed: {
            const warm = std.mem.eql(u8, mode, "warm") or std.mem.eql(u8, mode, "engine");
            const early = std.mem.eql(u8, mode, "early") or std.mem.eql(u8, mode, "engine");
            if (!warm and !early and !std.mem.eql(u8, mode, "base")) return error.UnknownMode;
            // A new Agent per task: reuse happens within a task, never across.
            var agent = engine.Agent.init(init.gpa, init.io, .{
                .base_url = base_url,
                .model = scenario,
                .api_key = "synthetic",
                .tools = &tools,
                .transport = if (warm) .warm else .repo,
                .dispatch = if (early) .early else .at_finish,
            });
            defer agent.deinit();
            const text = agent.run(prompt) catch |err| {
                metrics = agent.metrics;
                break :streamed .{ .err = err };
            };
            defer init.gpa.free(text);
            metrics = agent.metrics;
            break :streamed .{ .text = try arena.dupe(u8, text) };
        };

        const wall: u64 = @intCast(start.untilNow(init.io, .awake).toNanoseconds());
        const line = try std.json.Stringify.valueAlloc(arena, .{
            .mode = mode,
            .scenario = scenario,
            .wall_ns = wall,
            .first_text_ns = metrics.first_text_ns,
            .first_tool_ns = metrics.first_tool_ns,
            .decode_ns = metrics.decode_ns,
            .events = metrics.events,
            .turns = metrics.turns,
            .stale_retries = metrics.stale_retries,
            .reads = state.reads.load(.seq_cst),
            .writes = state.writes.load(.seq_cst),
            .err = if (outcome.err) |err| @errorName(err) else null,
            .text = outcome.text,
        }, .{});
        try std.Io.File.stdout().writeStreamingAll(init.io, line);
        try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
    }
}
