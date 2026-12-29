const std = @import("std");

/// Tool parameter schema
pub const ParameterSchema = struct {
    /// JSON Schema for the parameter
    json_schema: std.json.Value,

    /// Parameter name
    name: ?[]const u8 = null,

    /// Parameter description
    description: ?[]const u8 = null,

    /// Whether the parameter is required
    required: bool = true,
};

/// Tool execution context
pub const ToolExecutionContext = struct {
    /// Messages in the conversation
    messages: ?[]const @import("provider").language_model.LanguageModelV3Message = null,

    /// Abort signal for cancellation
    abort_signal: ?*std.atomic.Value(bool) = null,

    /// User-provided context
    user_context: ?*anyopaque = null,
};

/// Tool execution result
pub const ToolExecutionResult = union(enum) {
    /// Successful result
    success: std.json.Value,

    /// Error result
    @"error": ToolError,
};

pub const ToolError = struct {
    message: []const u8,
    code: ?[]const u8 = null,
    cause: ?anyerror = null,
};

/// Tool execution function type
pub const ExecuteFn = *const fn (
    input: std.json.Value,
    context: ToolExecutionContext,
) anyerror!ToolExecutionResult;

/// Callback when tool input becomes available
pub const OnInputAvailableFn = *const fn (
    input: std.json.Value,
    tool_call_id: []const u8,
    context: ToolExecutionContext,
) anyerror!void;

/// Tool approval requirement
pub const ApprovalRequirement = union(enum) {
    /// Always require approval
    always,
    /// Never require approval
    never,
    /// Custom function to determine approval
    custom: *const fn (input: std.json.Value, context: ToolExecutionContext) bool,
};

/// Tool definition
pub const Tool = struct {
    /// Tool name
    name: []const u8,

    /// Tool description
    description: ?[]const u8 = null,

    /// Parameter schema (JSON Schema)
    parameters: std.json.Value,

    /// Execute function
    execute: ?ExecuteFn = null,

    /// Callback when input is available (before execution)
    on_input_available: ?OnInputAvailableFn = null,

    /// Whether this tool requires approval before execution
    requires_approval: ApprovalRequirement = .never,

    /// Maximum execution time in milliseconds
    max_execution_time_ms: ?u64 = null,

    /// Create a tool with the given configuration
    pub fn create(config: ToolConfig) Tool {
        return .{
            .name = config.name,
            .description = config.description,
            .parameters = config.parameters,
            .execute = config.execute,
            .on_input_available = config.on_input_available,
            .requires_approval = config.requires_approval,
            .max_execution_time_ms = config.max_execution_time_ms,
        };
    }
};

/// Tool configuration for creation
pub const ToolConfig = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    parameters: std.json.Value,
    execute: ?ExecuteFn = null,
    on_input_available: ?OnInputAvailableFn = null,
    requires_approval: ApprovalRequirement = .never,
    max_execution_time_ms: ?u64 = null,
};

/// Dynamic tool (created at runtime by the model)
pub const DynamicTool = struct {
    /// Tool name
    name: []const u8,

    /// Tool description
    description: ?[]const u8 = null,

    /// Parameter schema
    parameters: std.json.Value,

    /// Whether this is a provider-side tool
    provider_executed: bool = false,
};

/// Convert a tool to function format. The two maps use allocator. The
/// parameter tree and strings still belong to the caller. An arena can
/// own both maps for the lifetime of the request.
pub fn toLanguageModelTool(allocator: std.mem.Allocator, tool: Tool) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);

    try obj.put(allocator, "type", std.json.Value{ .string = "function" });

    var func = std.json.ObjectMap.empty;
    errdefer func.deinit(allocator);
    try func.put(allocator, "name", std.json.Value{ .string = tool.name });

    if (tool.description) |desc| {
        try func.put(allocator, "description", std.json.Value{ .string = desc });
    }

    try func.put(allocator, "parameters", tool.parameters);

    try obj.put(allocator, "function", std.json.Value{ .object = func });

    return std.json.Value{ .object = obj };
}

/// Build a parameter schema. All maps and the required array use allocator.
/// Type and description strings are borrowed. Use an arena for the schema
/// and keep it alive until the last request using the tool completes.
pub fn createParameterSchema(allocator: std.mem.Allocator, properties: anytype) !std.json.Value {
    var schema = std.json.ObjectMap.empty;
    errdefer schema.deinit(allocator);
    try schema.put(allocator, "type", std.json.Value{ .string = "object" });

    var props = std.json.ObjectMap.empty;
    errdefer {
        for (props.values()) |*entry| entry.object.deinit(allocator);
        props.deinit(allocator);
    }
    var required = std.json.Array.init(allocator);
    errdefer required.deinit();

    inline for (@typeInfo(@TypeOf(properties)).@"struct".field_names) |name| {
        const value = @field(properties, name);
        var prop = std.json.ObjectMap.empty;
        errdefer prop.deinit(allocator);

        if (@hasField(@TypeOf(value), "type")) {
            try prop.put(allocator, "type", std.json.Value{ .string = value.type });
        }
        if (@hasField(@TypeOf(value), "description")) {
            // Coerce first, so a plain string and an optional both work.
            const description: ?[]const u8 = value.description;
            if (description) |desc| {
                try prop.put(allocator, "description", std.json.Value{ .string = desc });
            }
        }
        if (@hasField(@TypeOf(value), "required")) {
            if (value.required) {
                try required.append(std.json.Value{ .string = name });
            }
        }

        try props.put(allocator, name, std.json.Value{ .object = prop });
    }

    try schema.put(allocator, "properties", std.json.Value{ .object = props });
    try schema.put(allocator, "required", std.json.Value{ .array = required });

    return std.json.Value{ .object = schema };
}

test "createParameterSchema accepts plain and optional descriptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const schema = try createParameterSchema(arena.allocator(), .{
        .city = .{ .type = "string", .description = "City", .required = true },
        .unit = .{ .type = "string", .description = @as(?[]const u8, null) },
    });

    const properties = schema.object.get("properties").?.object;
    try std.testing.expectEqualStrings("City", properties.get("city").?.object.get("description").?.string);
    try std.testing.expect(properties.get("unit").?.object.get("description") == null);
    const required = schema.object.get("required").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), required.len);
    try std.testing.expectEqualStrings("city", required[0].string);
}

test "Tool creation" {
    const allocator = std.testing.allocator;

    var params = std.json.ObjectMap.empty;
    defer params.deinit(allocator);
    try params.put(allocator, "type", std.json.Value{ .string = "object" });

    const tool = Tool.create(.{
        .name = "test_tool",
        .description = "A test tool",
        .parameters = std.json.Value{ .object = params },
    });

    try std.testing.expectEqualStrings("test_tool", tool.name);
    try std.testing.expectEqualStrings("A test tool", tool.description.?);
}

test "ApprovalRequirement variants" {
    const always = ApprovalRequirement.always;
    try std.testing.expect(always == .always);

    const never = ApprovalRequirement.never;
    try std.testing.expect(never == .never);
}

fn checkToolSchema(allocator: std.mem.Allocator) !void {
    var schema = try createParameterSchema(allocator, .{
        .city = .{ .type = "string", .description = "City", .required = true },
        .unit = .{ .type = "string", .description = @as(?[]const u8, null) },
    });
    defer {
        var props = schema.object.get("properties").?.object;
        for (props.values()) |*entry| entry.object.deinit(allocator);
        props.deinit(allocator);
        var required = schema.object.get("required").?.array;
        required.deinit();
        schema.object.deinit(allocator);
    }
    const tool = Tool.create(.{ .name = "weather", .description = "Forecast", .parameters = schema });
    var encoded = try toLanguageModelTool(allocator, tool);
    defer encoded.object.deinit(allocator);
    var function = encoded.object.get("function").?.object;
    defer function.deinit(allocator);
    const params = function.get("parameters").?.object;
    try std.testing.expectEqualStrings("city", params.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("Forecast", function.get("description").?.string);
}

test "tool schema and function builders clean up on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkToolSchema, .{});
}
