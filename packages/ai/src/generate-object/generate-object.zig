const std = @import("std");
const validation = @import("validation.zig");
const provider_types = @import("provider");
const generate_text = @import("../generate-text/generate-text.zig");
const model_call = @import("../generate-text/model-call.zig");

const LanguageModelV3 = provider_types.LanguageModelV3;
const LanguageModelUsage = generate_text.LanguageModelUsage;
const ResponseMetadata = generate_text.ResponseMetadata;
const CallSettings = generate_text.CallSettings;
const Message = generate_text.Message;

/// Schema type for object generation
pub const Schema = struct {
    /// JSON Schema definition
    json_schema: std.json.Value,

    /// Optional name for the schema
    name: ?[]const u8 = null,

    /// Optional description
    description: ?[]const u8 = null,
};

/// Output mode for object generation
pub const OutputMode = enum {
    /// Use JSON mode (model outputs JSON)
    json,

    /// Use tool/function calling
    tool,

    /// Include the schema in the prompt for models without native structured output.
    auto,
};

/// Result of generateObject
pub const GenerateObjectResult = struct {
    /// The parsed object as JSON value
    object: std.json.Value,

    /// Raw text output from the model
    raw_text: []const u8,

    /// Token usage
    usage: LanguageModelUsage,

    /// Response metadata
    response: ResponseMetadata,

    /// Warnings from the model
    warnings: ?[]const []const u8 = null,

    /// Internal: holds the parsed JSON for cleanup
    _parsed: ?std.json.Parsed(std.json.Value) = null,

    /// Clean up resources
    pub fn deinit(self: *GenerateObjectResult) void {
        if (self._parsed) |p| {
            p.deinit();
        }
    }
};

/// Options for generateObject
pub const GenerateObjectOptions = struct {
    /// The language model to use
    model: *LanguageModelV3,

    /// Schema defining the expected object structure
    schema: Schema,

    /// System prompt
    system: ?[]const u8 = null,

    /// Simple text prompt (use this OR messages, not both)
    prompt: ?[]const u8 = null,

    /// Conversation messages (use this OR prompt, not both)
    messages: ?[]const Message = null,

    /// Output mode
    mode: OutputMode = .auto,

    /// Call settings
    settings: CallSettings = .{},

    /// Maximum retries on failure
    max_retries: u32 = 2,

    /// Schema name for tool mode
    schema_name: ?[]const u8 = null,

    /// Schema description for tool mode
    schema_description: ?[]const u8 = null,

    /// Request context for timeout/cancellation
    request_context: ?*const @import("../context.zig").RequestContext = null,

    /// Retry policy for automatic retries
    retry_policy: ?@import("../retry.zig").RetryPolicy = null,

    /// Error diagnostic out-parameter for rich error context on failure.
    error_diagnostic: ?*provider_types.ErrorDiagnostic = null,
};

/// Error types for object generation
pub const GenerateObjectError = error{
    ModelError,
    NetworkError,
    InvalidPrompt,
    InvalidSchema,
    ParseError,
    ValidationError,
    Cancelled,
    OutOfMemory,
};

/// Generate a structured object using a language model
pub fn generateObject(
    allocator: std.mem.Allocator,
    options: GenerateObjectOptions,
) GenerateObjectError!GenerateObjectResult {
    // Check request context for cancellation/timeout
    if (options.request_context) |ctx| {
        if (ctx.isDone()) return GenerateObjectError.Cancelled;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var call_options = try objectCallOptions(arena_allocator, options);
    call_options.error_diagnostic = options.error_diagnostic;
    const generated = try model_call.generate(options.model, call_options, arena_allocator);

    const raw_text = if (options.mode == .tool) blk: {
        var input: ?[]const u8 = null;
        for (generated.content) |item| {
            if (item != .tool_call) continue;
            const call = item.tool_call;
            if (input != null or !std.mem.eql(u8, call.tool_name, toolName(options))) return error.ParseError;
            input = call.input;
        }
        break :blk input orelse return error.ParseError;
    } else blk: {
        const content = try model_call.copyContent(arena_allocator, generated.content);
        break :blk try model_call.joinText(arena_allocator, content, .text);
    };

    // Parse JSON from model output. The parsed value also owns the strings of the result
    const parsed = parseOutput(allocator, options.mode, raw_text) catch |err| return switch (err) {
        error.OutOfMemory => GenerateObjectError.OutOfMemory,
        else => GenerateObjectError.ParseError,
    };
    errdefer parsed.deinit();
    try validation.checkOutput(allocator, options.schema.json_schema, parsed.value);
    const owned = parsed.arena.allocator();

    const metadata: @FieldType(LanguageModelV3.ResponseInfo, "metadata") = if (generated.response) |r| r.metadata else .{};
    return GenerateObjectResult{
        .object = parsed.value,
        ._parsed = parsed,
        .raw_text = try owned.dupe(u8, raw_text),
        .usage = model_call.mapUsage(generated.usage),
        .response = .{
            .id = try owned.dupe(u8, metadata.id orelse ""),
            .model_id = try owned.dupe(u8, metadata.model_id orelse options.model.getModelId()),
            .timestamp = metadata.timestamp orelse 0,
        },
        .warnings = try model_call.describeWarnings(owned, generated.warnings),
    };
}

pub fn toolName(options: anytype) []const u8 {
    return options.schema_name orelse options.schema.name orelse "response";
}

/// Tool arguments must be a single JSON value. Only textual answers can contain prose.
pub fn parseOutput(allocator: std.mem.Allocator, mode: OutputMode, text: []const u8) !std.json.Parsed(std.json.Value) {
    if (mode == .tool) return std.json.parseFromSlice(std.json.Value, allocator, text, .{ .allocate = .alloc_always });
    return parseJsonOutput(allocator, text);
}

/// Use the same provider contract for streaming and buffered object generation.
pub fn objectCallOptions(
    arena: std.mem.Allocator,
    options: anytype,
) (model_call.PromptError || error{InvalidSchema})!provider_types.LanguageModelV3CallOptions {
    try validation.checkSchema(arena, options.schema.json_schema);
    if (options.mode != .auto) {
        const messages = try model_call.initialMessages(arena, options.system, options.prompt, options.messages);
        const description = options.schema_description orelse options.schema.description;
        if (options.mode == .tool) {
            const name = toolName(options);
            if (name.len == 0) return error.InvalidSchema;
            return model_call.buildCallOptions(arena, messages.items, .{
                .settings = options.settings,
                .tools = &.{.{ .name = name, .description = description, .parameters = options.schema.json_schema }},
                .tool_choice = .{ .tool = name },
            });
        }
        var call = try model_call.buildCallOptions(arena, messages.items, .{ .settings = options.settings });
        const schema = provider_types.JsonValue.fromStdJson(arena, options.schema.json_schema) catch |err| switch (err) {
            error.Overflow => return error.InvalidSchema,
            error.OutOfMemory => return error.OutOfMemory,
        };
        call.response_format = .{ .json = .{
            .schema = schema,
            .name = options.schema_name orelse options.schema.name,
            .description = description,
        } };
        return call;
    }
    const schema_json = try std.json.Stringify.valueAlloc(arena, options.schema.json_schema, .{});
    const system = try std.mem.concat(arena, u8, &.{
        options.system orelse "",
        if (options.system != null) "\n\n" else "",
        "You must respond with a JSON object or array matching the following schema:\n",
        schema_json,
    });
    const messages = try model_call.initialMessages(arena, system, options.prompt, options.messages);
    return model_call.buildCallOptions(arena, messages.items, .{ .settings = options.settings });
}

/// Parse the first complete JSON object or array in model output, which may surround it with text
pub fn parseJsonOutput(
    allocator: std.mem.Allocator,
    text: []const u8,
) !std.json.Parsed(std.json.Value) {
    var found = false;
    var pos: usize = 0;
    while (std.mem.indexOfAnyPos(u8, text, pos, "{[")) |start| {
        found = true;
        // Output that was cut off must not be mistaken for one of its nested values
        const end = jsonEnd(text, start) orelse break;
        return std.json.parseFromSlice(std.json.Value, allocator, text[start..end], .{ .allocate = .alloc_always }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            pos = end;
            continue;
        };
    }
    return if (found) error.InvalidJson else error.NoJsonFound;
}

/// End of the bracketed value starting at `start`, or null if it is incomplete
fn jsonEnd(text: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var in_string = false;
    var i = start;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => if (in_string) {
                i += 1;
            },
            '"' => in_string = !in_string,
            '{', '[' => if (!in_string) {
                depth += 1;
            },
            '}', ']' => if (!in_string) {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
    }
    return null;
}

/// Returns false for an invalid schema, a mismatch, or allocation failure.
pub fn validateAgainstSchema(
    object: std.json.Value,
    schema: std.json.Value,
) bool {
    const allocator = std.heap.page_allocator;
    validation.checkSchema(allocator, schema) catch return false;
    validation.checkOutput(allocator, schema, object) catch return false;
    return true;
}

test "GenerateObjectOptions default values" {
    const model: LanguageModelV3 = undefined;
    const options = GenerateObjectOptions{
        .model = @constCast(&model),
        .prompt = "Generate a user",
        .schema = .{
            .json_schema = std.json.Value{ .object = std.json.ObjectMap.empty },
        },
    };
    try std.testing.expect(options.mode == .auto);
    try std.testing.expect(options.max_retries == 2);
}

test "parseJsonOutput simple object" {
    const allocator = std.testing.allocator;
    const text = "Here is the JSON: {\"name\": \"test\"}";

    const parsed = try parseJsonOutput(allocator, text);
    defer parsed.deinit();

    try std.testing.expect(parsed.value == .object);
}

test "generateObject returns valid JSON object from mock model" {
    const MockModel = struct {
        const Self = @This();

        const mock_content = [_]provider_types.LanguageModelV3Content{
            .{ .text = .{ .text = "{\"name\":\"Alice\",\"age\":30}" } },
        };

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-json";
        }

        pub fn getSupportedUrls(
            _: *const Self,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.SupportedUrlsResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .failure = error.Unsupported });
        }

        pub fn doGenerate(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callback: *const fn (?*anyopaque, LanguageModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            callback(ctx, .{ .success = .{
                .content = &mock_content,
                .finish_reason = .stop,
                .usage = provider_types.LanguageModelV3Usage.initWithTotals(15, 25),
            } });
        }

        pub fn doStream(
            _: *const Self,
            _: provider_types.LanguageModelV3CallOptions,
            _: std.mem.Allocator,
            callbacks: LanguageModelV3.StreamCallbacks,
        ) void {
            callbacks.on_complete(callbacks.ctx, null);
        }
    };

    var mock = MockModel{};
    var model = provider_types.asLanguageModel(MockModel, &mock);

    var result = try generateObject(std.testing.allocator, .{
        .model = &model,
        .prompt = "Generate a person",
        .schema = .{
            .json_schema = std.json.Value{ .object = std.json.ObjectMap.empty },
        },
    });
    defer result.deinit();

    // Should have parsed JSON object from model
    try std.testing.expectEqualStrings("{\"name\":\"Alice\",\"age\":30}", result.raw_text);
    try std.testing.expect(result.object == .object);
}
