const std = @import("std");
const validation = @import("validation.zig");
const provider_types = @import("provider");
const generate_text = @import("../generate-text/generate-text.zig");
const generate_object = @import("generate-object.zig");
const model_call = @import("../generate-text/model-call.zig");

const LanguageModelV3 = provider_types.LanguageModelV3;
const LanguageModelUsage = generate_text.LanguageModelUsage;
const ResponseMetadata = generate_text.ResponseMetadata;
const CallSettings = generate_text.CallSettings;
const Message = generate_text.Message;
const Schema = generate_object.Schema;
const OutputMode = generate_object.OutputMode;

/// Stream part types for object streaming
pub const ObjectStreamPart = union(enum) {
    /// Partial JSON delta
    partial: PartialDelta,

    /// Object update (new partial parse available)
    object_update: ObjectUpdate,

    /// Stream finished
    finish: ObjectFinish,

    /// Error occurred
    @"error": ObjectError,
};

pub const PartialDelta = struct {
    text: []const u8,
};

pub const ObjectUpdate = struct {
    /// The current partial object (may be incomplete), valid until the next part
    partial_object: std.json.Value,
};

pub const ObjectFinish = struct {
    /// The final complete object
    object: std.json.Value,
    /// Token usage
    usage: LanguageModelUsage,
};

pub const ObjectError = struct {
    message: []const u8,
    code: ?[]const u8 = null,
};

/// Callbacks for streaming object generation
pub const ObjectStreamCallbacks = struct {
    /// Called for each stream part
    on_part: *const fn (part: ObjectStreamPart, context: ?*anyopaque) void,

    /// Called when an error occurs
    on_error: *const fn (err: anyerror, context: ?*anyopaque) void,

    /// Called when streaming completes
    on_complete: *const fn (context: ?*anyopaque) void,

    /// User context passed to callbacks
    context: ?*anyopaque = null,
};

/// Options for streamObject
pub const StreamObjectOptions = struct {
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

    /// Explicit metadata takes precedence over the schema defaults.
    schema_name: ?[]const u8 = null,
    schema_description: ?[]const u8 = null,

    /// Call settings
    settings: CallSettings = .{},

    /// Maximum retries on failure
    max_retries: u32 = 2,

    /// Stream callbacks
    callbacks: ObjectStreamCallbacks,

    /// Request context for timeout/cancellation
    request_context: ?*const @import("../context.zig").RequestContext = null,

    /// Retry policy for automatic retries
    retry_policy: ?@import("../retry.zig").RetryPolicy = null,
};

/// Result handle for streaming object generation
pub const StreamObjectResult = struct {
    allocator: std.mem.Allocator,
    options: StreamObjectOptions,

    /// The accumulated raw text
    raw_text: std.ArrayList(u8),

    /// Current partial object (may be null if parsing failed)
    partial_object: ?std.json.Value = null,

    /// Final object (set when complete)
    object: ?std.json.Value = null,

    /// Current usage
    usage: LanguageModelUsage = .{},

    /// Response metadata
    response: ?ResponseMetadata = null,

    /// Whether streaming is complete
    is_complete: bool = false,

    /// Internal: owns `partial_object` and `object`
    _parsed: ?std.json.Parsed(std.json.Value) = null,

    pub fn init(allocator: std.mem.Allocator, options: StreamObjectOptions) StreamObjectResult {
        return .{
            .allocator = allocator,
            .options = options,
            .raw_text = std.ArrayList(u8).empty,
        };
    }

    pub fn deinit(self: *StreamObjectResult) void {
        self.raw_text.deinit(self.allocator);
        if (self._parsed) |parsed| parsed.deinit();
    }

    /// Get the current partial object
    pub fn getPartialObject(self: *const StreamObjectResult) ?std.json.Value {
        return self.partial_object;
    }

    /// Get the final object (only valid after completion)
    pub fn getObject(self: *const StreamObjectResult) ?std.json.Value {
        return self.object;
    }

    /// Get the accumulated raw text
    pub fn getRawText(self: *const StreamObjectResult) []const u8 {
        return self.raw_text.items;
    }

    /// Process a stream part (internal use)
    pub fn processPart(self: *StreamObjectResult, part: ObjectStreamPart) !void {
        switch (part) {
            .partial => |delta| {
                try self.raw_text.appendSlice(self.allocator, delta.text);
                if (self._parsed) |parsed| parsed.deinit();
                self._parsed = null;
                self.partial_object = null;
                self._parsed = generate_object.parseOutput(self.allocator, self.options.mode, self.raw_text.items) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Not complete yet
                    else => return,
                };
                self.partial_object = self._parsed.?.value;
            },
            .object_update => |update| {
                self.partial_object = update.partial_object;
            },
            .finish => |finish| {
                self.object = finish.object;
                self.usage = finish.usage;
                self.is_complete = true;
            },
            .@"error" => {},
        }
    }
};

/// Error types for stream object
pub const StreamObjectError = error{
    ModelError,
    NetworkError,
    InvalidPrompt,
    InvalidSchema,
    ParseError,
    Cancelled,
    OutOfMemory,
};

/// Collects the model stream into the result and forwards it to the user callbacks
const ObjectBridge = struct {
    result: *StreamObjectResult,
    callbacks: ObjectStreamCallbacks,
    failed: bool = false,
    completed: bool = false,
    received_tool: bool = false,

    fn emit(self: *ObjectBridge, part: ObjectStreamPart) void {
        self.result.processPart(part) catch |err| return self.fail(err);
        self.callbacks.on_part(part, self.callbacks.context);
    }

    fn fail(self: *ObjectBridge, err: anyerror) void {
        self.failed = true;
        self.callbacks.on_error(err, self.callbacks.context);
    }

    fn appendText(self: *ObjectBridge, text: []const u8) void {
        self.emit(.{ .partial = .{ .text = text } });
        if (self.result.partial_object) |object| {
            self.callbacks.on_part(.{ .object_update = .{ .partial_object = object } }, self.callbacks.context);
        }
    }

    fn onPart(ctx: ?*anyopaque, part: provider_types.LanguageModelV3StreamPart) void {
        const self: *ObjectBridge = @ptrCast(@alignCast(ctx.?));
        if (self.failed) return;
        const options = self.result.options;
        switch (part) {
            .text_delta => |d| if (options.mode != .tool) self.appendText(d.delta),
            // Providers can send both input deltas and the completed call.
            // Read only the completed arguments so they cannot be counted twice.
            .tool_call => |call| if (options.mode == .tool) {
                if (self.received_tool or !std.mem.eql(u8, call.tool_name, generate_object.toolName(options))) {
                    return self.fail(error.ParseError);
                }
                self.received_tool = true;
                self.appendText(call.input);
            },
            .finish => |finish| self.result.usage = model_call.mapUsage(finish.usage),
            .@"error" => |e| {
                self.failed = true;
                self.emit(.{ .@"error" = .{ .message = e.message orelse "Unknown error" } });
            },
            else => {},
        }
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *ObjectBridge = @ptrCast(@alignCast(ctx.?));
        self.fail(err);
    }

    fn onComplete(ctx: ?*anyopaque, _: ?LanguageModelV3.StreamCompleteInfo) void {
        const self: *ObjectBridge = @ptrCast(@alignCast(ctx.?));
        self.completed = true;
    }
};

/// Stream object generation using a language model.
/// All callbacks run before this returns. Once streaming has started, failures are
/// reported through `on_error`. Free the result with `deinit` and `allocator.destroy`.
pub fn streamObject(
    allocator: std.mem.Allocator,
    options: StreamObjectOptions,
) StreamObjectError!*StreamObjectResult {
    // Check request context for cancellation/timeout
    if (options.request_context) |ctx| {
        if (ctx.isDone()) return StreamObjectError.Cancelled;
    }

    // Request-scoped data
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const call_options = try generate_object.objectCallOptions(arena.allocator(), options);

    // Create result handle
    const result = allocator.create(StreamObjectResult) catch return StreamObjectError.OutOfMemory;
    result.* = StreamObjectResult.init(allocator, options);

    // doStream completes all callbacks before returning, so the bridge can live here
    var bridge = ObjectBridge{ .result = result, .callbacks = options.callbacks };
    options.model.doStream(call_options, arena.allocator(), .{
        .on_part = ObjectBridge.onPart,
        .on_error = ObjectBridge.onError,
        .on_complete = ObjectBridge.onComplete,
        .ctx = &bridge,
    });
    if (bridge.completed and !bridge.failed) {
        if (result.partial_object) |object| {
            validation.checkOutput(allocator, options.schema.json_schema, object) catch |err| bridge.fail(err);
            if (!bridge.failed) bridge.emit(.{ .finish = .{ .object = object, .usage = result.usage } });
        } else {
            bridge.fail(error.ParseError);
        }
    }
    if (bridge.completed) options.callbacks.on_complete(options.callbacks.context);
    return result;
}

test "StreamObjectResult init and deinit" {
    const allocator = std.testing.allocator;
    const callbacks = ObjectStreamCallbacks{
        .on_part = struct {
            fn f(_: ObjectStreamPart, _: ?*anyopaque) void {}
        }.f,
        .on_error = struct {
            fn f(_: anyerror, _: ?*anyopaque) void {}
        }.f,
        .on_complete = struct {
            fn f(_: ?*anyopaque) void {}
        }.f,
    };

    const model: LanguageModelV3 = undefined;
    var result = StreamObjectResult.init(allocator, .{
        .model = @constCast(&model),
        .prompt = "Generate a user",
        .schema = .{
            .json_schema = std.json.Value{ .object = std.json.ObjectMap.empty },
        },
        .callbacks = callbacks,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 0), result.raw_text.items.len);
}
