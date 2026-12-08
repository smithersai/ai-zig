const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const json_value = @import("provider").json_value;
const options_mod = @import("mistral-options.zig");

/// Prepared tools result
pub const PreparedTools = struct {
    /// Mistral-formatted tools
    tools: ?[]const MistralTool,

    /// Tool choice
    tool_choice: ?options_mod.MistralToolChoice,

    /// Warnings generated during preparation
    warnings: []const shared.SharedV3Warning,
};

/// Mistral tool format
pub const MistralTool = struct {
    type: []const u8 = "function",
    function: MistralFunction,
};

/// Mistral function definition
pub const MistralFunction = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    parameters: json_value.JsonValue,
    strict: ?bool = null,
};

/// Prepare tools for Mistral API
pub fn prepareTools(
    allocator: std.mem.Allocator,
    tools: ?[]const lm.LanguageModelV3CallOptions.Tool,
    tool_choice: ?lm.LanguageModelV3ToolChoice,
) !PreparedTools {
    var warnings = std.ArrayList(shared.SharedV3Warning).empty;

    // Handle empty or null tools
    if (tools == null or tools.?.len == 0) {
        return .{
            .tools = null,
            .tool_choice = null,
            .warnings = &[_]shared.SharedV3Warning{},
        };
    }

    const tool_list = tools.?;
    var mistral_tools = try allocator.alloc(MistralTool, tool_list.len);
    var tool_count: usize = 0;

    for (tool_list) |tool| {
        switch (tool) {
            .function => |func| {
                mistral_tools[tool_count] = .{
                    .type = "function",
                    .function = .{
                        .name = func.name,
                        .description = func.description,
                        .parameters = func.input_schema,
                        .strict = func.strict,
                    },
                };
                tool_count += 1;
            },
            .provider => |prov| {
                try warnings.append(allocator, .{
                    .unsupported = .{
                        .feature = try std.fmt.allocPrint(
                            allocator,
                            "provider-defined tool {s}",
                            .{prov.id},
                        ),
                    },
                });
            },
        }
    }

    // Resize to actual count
    mistral_tools = try allocator.realloc(mistral_tools, tool_count);

    // Convert tool choice
    var mistral_tool_choice: ?options_mod.MistralToolChoice = null;
    if (tool_choice) |choice| {
        mistral_tool_choice = switch (choice) {
            .auto => .auto,
            .none => .none,
            .required => .any,
            .tool => |t| blk: {
                // Filter tools to only the specified one
                const tool_name = t.tool_name;
                var filtered = std.ArrayList(MistralTool).empty;
                for (mistral_tools) |tool| {
                    if (std.mem.eql(u8, tool.function.name, tool_name)) {
                        try filtered.append(allocator, tool);
                    }
                }
                mistral_tools = try filtered.toOwnedSlice(allocator);
                break :blk .any;
            },
        };
    }

    return .{
        .tools = if (tool_count > 0) mistral_tools else null,
        .tool_choice = mistral_tool_choice,
        .warnings = try warnings.toOwnedSlice(allocator),
    };
}

/// Serialize tools to JSON
pub fn serializeToolsToJson(
    allocator: std.mem.Allocator,
    tools: []const MistralTool,
) !std.json.Value {
    var array = std.json.Array.init(allocator);

    for (tools) |tool| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "type", .{ .string = tool.type });

        var func_obj = std.json.ObjectMap.empty;
        try func_obj.put(allocator, "name", .{ .string = tool.function.name });
        if (tool.function.description) |desc| {
            try func_obj.put(allocator, "description", .{ .string = desc });
        }
        const params_std_json = try tool.function.parameters.toStdJson(allocator);
        try func_obj.put(allocator, "parameters", params_std_json);
        if (tool.function.strict) |strict| {
            try func_obj.put(allocator, "strict", .{ .bool = strict });
        }

        try obj.put(allocator, "function", .{ .object = func_obj });
        try array.append(.{ .object = obj });
    }

    return .{ .array = array };
}

test "prepareTools empty" {
    const allocator = std.testing.allocator;
    const result = try prepareTools(allocator, null, null);
    try std.testing.expect(result.tools == null);
    try std.testing.expect(result.tool_choice == null);
}
