//! Shared plumbing between the SDK functions and the provider-level model interface.
const std = @import("std");
const provider_types = @import("provider");
const generate_text = @import("generate-text.zig");

const CallOptions = provider_types.LanguageModelV3CallOptions;
const CallSettings = generate_text.CallSettings;
const ContentPart = generate_text.ContentPart;
const JsonValue = provider_types.JsonValue;
const LanguageModelV3 = provider_types.LanguageModelV3;
const Message = generate_text.Message;
const ToolCall = generate_text.ToolCall;
const ToolChoice = generate_text.ToolChoice;
const ToolDefinition = generate_text.ToolDefinition;
const ToolResult = generate_text.ToolResult;

const MessageContent = provider_types.LanguageModelV3Message.MessageContent;
const UserPart = @typeInfo(@FieldType(MessageContent, "user")).pointer.child;
const AssistantPart = @typeInfo(@FieldType(MessageContent, "assistant")).pointer.child;
const ToolResultPart = @typeInfo(@FieldType(MessageContent, "tool")).pointer.child;
const FilePart = @FieldType(UserPart, "file");

pub const PromptError = error{ InvalidPrompt, OutOfMemory };

/// Start a conversation from `system` and exactly one of `prompt` and `messages`.
pub fn initialMessages(
    arena: std.mem.Allocator,
    system: ?[]const u8,
    prompt: ?[]const u8,
    messages: ?[]const Message,
) PromptError!std.ArrayList(Message) {
    if ((prompt == null) == (messages == null)) return error.InvalidPrompt;

    var list = std.ArrayList(Message).empty;
    if (system) |text| try list.append(arena, .{ .role = .system, .content = .{ .text = text } });
    if (prompt) |text| try list.append(arena, .{ .role = .user, .content = .{ .text = text } });
    if (messages) |items| try list.appendSlice(arena, items);
    return list;
}

pub const CallInput = struct {
    settings: CallSettings,
    tools: ?[]const ToolDefinition = null,
    tool_choice: ToolChoice = .auto,
    error_diagnostic: ?*provider_types.ErrorDiagnostic = null,
};

pub fn buildCallOptions(arena: std.mem.Allocator, messages: []const Message, input: CallInput) PromptError!CallOptions {
    const settings = input.settings;
    const tools = try toProviderTools(arena, input.tools orelse &.{});
    return .{
        .prompt = try toProviderPrompt(arena, messages),
        .max_output_tokens = settings.max_output_tokens,
        .temperature = toF32(settings.temperature),
        .stop_sequences = settings.stop_sequences,
        .top_p = toF32(settings.top_p),
        .top_k = settings.top_k,
        .presence_penalty = toF32(settings.presence_penalty),
        .frequency_penalty = toF32(settings.frequency_penalty),
        .seed = toProviderSeed(settings.seed),
        .tools = tools,
        .tool_choice = if (tools == null) null else switch (input.tool_choice) {
            .auto => .auto,
            .none => .none,
            .required => .required,
            .tool => |name| .{ .tool = .{ .tool_name = name } },
        },
        .error_diagnostic = input.error_diagnostic,
    };
}

fn toF32(value: ?f64) ?f32 {
    return if (value) |v| @floatCast(v) else null;
}

/// Providers take a signed seed, so keep the bits that fit a positive one.
pub fn toProviderSeed(seed: ?u64) ?i64 {
    return if (seed) |s| @intCast(s & std.math.maxInt(i64)) else null;
}

fn promptJson(arena: std.mem.Allocator, value: std.json.Value) PromptError!JsonValue {
    return JsonValue.fromStdJson(arena, value) catch |err| switch (err) {
        error.Overflow => error.InvalidPrompt,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn toProviderTools(arena: std.mem.Allocator, tools: []const ToolDefinition) PromptError!?[]const CallOptions.Tool {
    if (tools.len == 0) return null;
    const converted = try arena.alloc(CallOptions.Tool, tools.len);
    for (tools, converted) |tool, *out| {
        out.* = .{ .function = .{
            .name = tool.name,
            .description = tool.description,
            .input_schema = try promptJson(arena, tool.parameters),
        } };
    }
    return converted;
}

/// Content that a role cannot carry is an error, so that nothing is dropped silently.
fn toProviderPrompt(arena: std.mem.Allocator, messages: []const Message) PromptError!provider_types.LanguageModelV3Prompt {
    const converted = try arena.alloc(provider_types.LanguageModelV3Message, messages.len);
    for (messages, converted) |message, *out| {
        const parts: []const ContentPart = switch (message.content) {
            .parts => |parts| parts,
            .text => |text| try arena.dupe(ContentPart, &.{.{ .text = .{ .text = text } }}),
        };
        out.* = switch (message.role) {
            .system => blk: {
                for (parts) |part| if (part != .text) return error.InvalidPrompt;
                break :blk provider_types.language_model.systemMessage(try joinText(arena, parts, .text));
            },
            .user => .{ .role = .user, .content = .{ .user = try convertParts(UserPart, arena, parts, toUserPart) } },
            .assistant => .{ .role = .assistant, .content = .{ .assistant = try convertParts(AssistantPart, arena, parts, toAssistantPart) } },
            .tool => .{ .role = .tool, .content = .{ .tool = try convertParts(ToolResultPart, arena, parts, toToolPart) } },
        };
    }
    return converted;
}

fn convertParts(
    comptime Part: type,
    arena: std.mem.Allocator,
    parts: []const ContentPart,
    comptime convert: fn (std.mem.Allocator, ContentPart) PromptError!Part,
) PromptError![]const Part {
    const converted = try arena.alloc(Part, parts.len);
    for (parts, converted) |part, *out| out.* = try convert(arena, part);
    return converted;
}

fn toUserPart(_: std.mem.Allocator, part: ContentPart) PromptError!UserPart {
    return switch (part) {
        .text => |text| .{ .text = .{ .text = text.text } },
        .file => |file| .{ .file = toFilePart(file) },
        else => error.InvalidPrompt,
    };
}

fn toAssistantPart(arena: std.mem.Allocator, part: ContentPart) PromptError!AssistantPart {
    return switch (part) {
        .text => |text| .{ .text = .{ .text = text.text } },
        .file => |file| .{ .file = toFilePart(file) },
        .reasoning => |reasoning| .{ .reasoning = .{ .text = reasoning.text } },
        .tool_call => |call| .{ .tool_call = .{
            .tool_call_id = call.tool_call_id,
            .tool_name = call.tool_name,
            .input = try promptJson(arena, call.input),
            .provider_executed = call.provider_executed,
        } },
        .tool_result => .{ .tool_result = try toToolPart(arena, part) },
    };
}

fn toToolPart(arena: std.mem.Allocator, part: ContentPart) PromptError!ToolResultPart {
    if (part != .tool_result) return error.InvalidPrompt;
    const result = part.tool_result;
    return .{
        .tool_call_id = result.tool_call_id,
        .tool_name = result.tool_name,
        .output = switch (result.output) {
            .string => |text| .{ .text = .{ .value = text } },
            else => .{ .json = .{ .value = try promptJson(arena, result.output) } },
        },
    };
}

fn toFilePart(file: generate_text.FilePart) FilePart {
    const is_url = std.ascii.startsWithIgnoreCase(file.data, "https://") or
        std.ascii.startsWithIgnoreCase(file.data, "http://");
    return .{
        .data = if (is_url) .{ .url = file.data } else .{ .binary = file.data },
        .media_type = file.mime_type,
    };
}

/// Call the model. Providers finish their callback before `doGenerate` returns.
pub fn generate(
    model: *LanguageModelV3,
    call_options: CallOptions,
    arena: std.mem.Allocator,
) error{ModelError}!LanguageModelV3.GenerateSuccess {
    const Capture = struct {
        result: ?LanguageModelV3.GenerateResult = null,

        fn onResult(ptr: ?*anyopaque, result: LanguageModelV3.GenerateResult) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.result = result;
        }
    };
    var capture: Capture = .{};
    model.doGenerate(call_options, arena, Capture.onResult, &capture);
    return switch (capture.result orelse return error.ModelError) {
        .success => |success| success,
        .failure => error.ModelError,
    };
}

/// Copy generated content into `arena`. Sources have no SDK-level part and are left out.
pub fn copyContent(
    arena: std.mem.Allocator,
    content: []const provider_types.LanguageModelV3Content,
) error{ OutOfMemory, ModelError }![]const ContentPart {
    var parts = std.ArrayList(ContentPart).empty;
    for (content) |item| {
        try parts.append(arena, switch (item) {
            .text => |text| .{ .text = .{ .text = try arena.dupe(u8, text.text) } },
            .reasoning => |reasoning| .{ .reasoning = .{ .text = try arena.dupe(u8, reasoning.text) } },
            .file => |file| .{ .file = .{
                .data = file.data.asBytes(arena) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidBase64 => return error.ModelError,
                },
                .mime_type = try arena.dupe(u8, file.media_type),
            } },
            .tool_call => |call| .{ .tool_call = try copyToolCall(arena, call) },
            .tool_result => |result| .{ .tool_result = try copyToolResult(arena, result) },
            .source => continue,
        });
    }
    return parts.toOwnedSlice(arena);
}

pub fn copyToolCall(arena: std.mem.Allocator, call: provider_types.LanguageModelV3ToolCall) error{OutOfMemory}!ToolCall {
    return .{
        .tool_call_id = try arena.dupe(u8, call.tool_call_id),
        .tool_name = try arena.dupe(u8, call.tool_name),
        .input = try parseToolInput(arena, call.input),
        .provider_executed = call.provider_executed,
    };
}

pub fn copyToolResult(arena: std.mem.Allocator, result: provider_types.LanguageModelV3ToolResult) error{OutOfMemory}!ToolResult {
    return .{
        .tool_call_id = try arena.dupe(u8, result.tool_call_id),
        .tool_name = try arena.dupe(u8, result.tool_name),
        .output = try copyJson(arena, try result.result.toStdJson(arena)),
    };
}

/// Models may send no arguments at all, or text that is not JSON. Such text is kept as a string.
fn parseToolInput(arena: std.mem.Allocator, input: []const u8) error{OutOfMemory}!std.json.Value {
    if (std.mem.trim(u8, input, " \t\r\n").len == 0) return .{ .object = .empty };
    return std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .string = try arena.dupe(u8, input) },
    };
}

fn copyJson(arena: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}!std.json.Value {
    switch (value) {
        .null, .bool, .integer, .float => return value,
        .number_string => |text| return .{ .number_string = try arena.dupe(u8, text) },
        .string => |text| return .{ .string = try arena.dupe(u8, text) },
        .array => |items| {
            var copy = std.json.Array.init(arena);
            for (items.items) |item| try copy.append(try copyJson(arena, item));
            return .{ .array = copy };
        },
        .object => |object| {
            var copy: std.json.ObjectMap = .empty;
            var iter = object.iterator();
            while (iter.next()) |entry| {
                try copy.put(arena, try arena.dupe(u8, entry.key_ptr.*), try copyJson(arena, entry.value_ptr.*));
            }
            return .{ .object = copy };
        },
    }
}

/// Join the text of all parts of one kind.
pub fn joinText(
    arena: std.mem.Allocator,
    parts: []const ContentPart,
    comptime kind: enum { text, reasoning },
) error{OutOfMemory}![]const u8 {
    var text = std.ArrayList(u8).empty;
    for (parts) |part| {
        if (part == @field(std.meta.Tag(ContentPart), @tagName(kind))) {
            try text.appendSlice(arena, @field(part, @tagName(kind)).text);
        }
    }
    return text.toOwnedSlice(arena);
}

pub fn selectParts(
    comptime Part: type,
    arena: std.mem.Allocator,
    parts: []const ContentPart,
    comptime name: []const u8,
) error{OutOfMemory}![]const Part {
    var selected = std.ArrayList(Part).empty;
    for (parts) |part| {
        if (part == @field(std.meta.Tag(ContentPart), name)) try selected.append(arena, @field(part, name));
    }
    return selected.toOwnedSlice(arena);
}

pub const ToolRound = struct {
    results: []const ToolResult,
    /// Tools ran and no call is left for the caller, so the model can continue
    can_continue: bool,
};

/// Run the tools the model asked for. Calls without a matching `execute`, or whose
/// arguments are not a JSON object, are left for the caller.
pub fn executeTools(
    arena: std.mem.Allocator,
    tools: ?[]const ToolDefinition,
    context: ?*anyopaque,
    request: ?*const @import("../context.zig").RequestContext,
    calls: []const ToolCall,
) error{ ToolExecutionError, OutOfMemory, Cancelled }!ToolRound {
    var results = std.ArrayList(ToolResult).empty;
    var unresolved = false;
    for (calls) |call| {
        if (call.provider_executed) continue;
        const execute = findExecute(tools orelse &.{}, call) orelse {
            unresolved = true;
            continue;
        };
        // A provider callback or an earlier tool may have cancelled this batch.
        if (request) |ctx| {
            if (ctx.isDone()) return error.Cancelled;
        }
        const output = execute(call.input, context) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ToolExecutionError,
        };
        try results.append(arena, .{
            .tool_call_id = call.tool_call_id,
            .tool_name = call.tool_name,
            .output = try copyJson(arena, output),
        });
    }
    // Also cover cancellation by the last tool or a reply with no local tools.
    if (request) |ctx| {
        if (ctx.isDone()) return error.Cancelled;
    }
    return .{
        .can_continue = results.items.len > 0 and !unresolved,
        .results = try results.toOwnedSlice(arena),
    };
}

fn findExecute(tools: []const ToolDefinition, call: ToolCall) @FieldType(ToolDefinition, "execute") {
    if (call.input != .object) return null;
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, call.tool_name)) return tool.execute;
    }
    return null;
}

/// Add what the model said and what its tools returned to the conversation.
pub fn appendToolRound(
    arena: std.mem.Allocator,
    messages: *std.ArrayList(Message),
    content: []const ContentPart,
    results: []const ToolResult,
) error{OutOfMemory}!void {
    const parts = try arena.alloc(ContentPart, results.len);
    for (results, parts) |result, *part| part.* = .{ .tool_result = result };
    try messages.append(arena, .{ .role = .assistant, .content = .{ .parts = content } });
    try messages.append(arena, .{ .role = .tool, .content = .{ .parts = parts } });
}

pub fn mapFinishReason(reason: provider_types.LanguageModelV3FinishReason) generate_text.FinishReason {
    return switch (reason) {
        .stop => .stop,
        .length => .length,
        .tool_calls => .tool_calls,
        .content_filter => .content_filter,
        .@"error", .other => .other,
        .unknown => .unknown,
    };
}

pub fn mapUsage(usage: provider_types.LanguageModelV3Usage) generate_text.LanguageModelUsage {
    var mapped = generate_text.LanguageModelUsage{
        .input_tokens = usage.input_tokens.total,
        .output_tokens = usage.output_tokens.total,
        .reasoning_tokens = usage.output_tokens.reasoning,
        .cached_input_tokens = usage.input_tokens.cache_read,
    };
    mapped.total_tokens = mapped.knownTotal();
    return mapped;
}

test "mapUsage sums only reported totals and distinguishes zero from missing usage" {
    const Usage = provider_types.LanguageModelV3Usage;
    const expectEqual = std.testing.expectEqual;
    try expectEqual(null, mapUsage(Usage.init()).total_tokens);
    try expectEqual(0, mapUsage(Usage.initWithTotals(0, null)).total_tokens.?);
    try expectEqual(3, mapUsage(Usage.initWithTotals(3, null)).total_tokens.?);
    try expectEqual(5, mapUsage(Usage.initWithTotals(null, 5)).total_tokens.?);
    try expectEqual(std.math.maxInt(u64), mapUsage(Usage.initWithTotals(std.math.maxInt(u64), 1)).total_tokens.?);

    const usage = mapUsage(.{
        .input_tokens = .{ .total = 3, .cache_read = 2 },
        .output_tokens = .{ .total = 5, .reasoning = 4 },
    });
    try expectEqual(8, usage.total_tokens.?);
    try expectEqual(2, usage.cached_input_tokens.?);
    try expectEqual(4, usage.reasoning_tokens.?);
}

pub fn describeWarnings(
    arena: std.mem.Allocator,
    warnings: []const provider_types.SharedV3Warning,
) error{OutOfMemory}!?[]const []const u8 {
    if (warnings.len == 0) return null;
    const described = try arena.alloc([]const u8, warnings.len);
    for (warnings, described) |warning, *out| {
        out.* = warning.describe(arena) catch return error.OutOfMemory;
    }
    return described;
}
