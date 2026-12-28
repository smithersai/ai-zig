const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const api = @import("openai-chat-api.zig");

/// Options for converting messages
pub const ConvertOptions = struct {
    /// The prompt to convert
    prompt: lm.LanguageModelV3Prompt,

    /// System message mode
    system_message_mode: SystemMessageMode = .system,

    pub const SystemMessageMode = enum {
        system,
        developer,
        remove,
    };
};

/// Result of converting messages
pub const ConvertResult = struct {
    /// The converted messages
    messages: []api.OpenAIChatRequest.RequestMessage,

    /// Any warnings generated during conversion
    warnings: []shared.SharedV3Warning,

    /// Owns nested buffers created during conversion. Prompt strings stay borrowed.
    _arena: ?std.heap.ArenaAllocator = null,
};

/// Convert language model prompt to OpenAI chat messages
pub fn convertToOpenAIChatMessages(
    allocator: std.mem.Allocator,
    options: ConvertOptions,
) !ConvertResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const nested = arena.allocator();
    var messages = std.ArrayList(api.OpenAIChatRequest.RequestMessage).empty;
    defer messages.deinit(allocator);
    var warnings = std.ArrayList(shared.SharedV3Warning).empty;

    for (options.prompt) |msg| {
        if (msg.role == .tool) {
            // Every tool call needs its own answer
            for (msg.content.tool) |part| {
                try messages.append(allocator, try convertToolResult(nested, part, &warnings));
            }
            continue;
        }
        const converted = try convertMessage(nested, msg, options.system_message_mode);
        if (converted) |m| {
            try messages.append(allocator, m);
        }
    }

    const converted_messages = try messages.toOwnedSlice(allocator);
    errdefer allocator.free(converted_messages);
    return .{
        .messages = converted_messages,
        .warnings = try allocator.dupe(shared.SharedV3Warning, warnings.items),
        ._arena = arena,
    };
}

fn convertMessage(
    allocator: std.mem.Allocator,
    message: lm.LanguageModelV3Message,
    system_mode: ConvertOptions.SystemMessageMode,
) !?api.OpenAIChatRequest.RequestMessage {
    switch (message.role) {
        .system => {
            // Handle system message based on mode
            switch (system_mode) {
                .remove => return null,
                .system => return .{
                    .role = "system",
                    .content = .{ .text = message.content.system },
                },
                .developer => return .{
                    .role = "developer",
                    .content = .{ .text = message.content.system },
                },
            }
        },
        .user => {
            const parts = message.content.user;
            if (parts.len == 1) {
                // Single text part can be sent as simple string
                switch (parts[0]) {
                    .text => |t| return .{
                        .role = "user",
                        .content = .{ .text = t.text },
                    },
                    .file => {
                        // File parts need multipart content
                        var content_parts = try allocator.alloc(api.OpenAIChatRequest.ContentPart, parts.len);
                        for (parts, 0..) |part, i| {
                            content_parts[i] = try convertUserPart(allocator, part);
                        }
                        return .{
                            .role = "user",
                            .content = .{ .parts = content_parts },
                        };
                    },
                }
            } else {
                // Multiple parts need array content
                var content_parts = try allocator.alloc(api.OpenAIChatRequest.ContentPart, parts.len);
                for (parts, 0..) |part, i| {
                    content_parts[i] = try convertUserPart(allocator, part);
                }
                return .{
                    .role = "user",
                    .content = .{ .parts = content_parts },
                };
            }
        },
        .assistant => {
            const parts = message.content.assistant;
            var text_content: ?[]const u8 = null;
            var tool_calls = std.ArrayList(api.OpenAIChatResponse.ToolCall).empty;

            for (parts) |part| {
                switch (part) {
                    .text => |t| {
                        // Accumulate text content
                        if (text_content) |existing| {
                            text_content = try std.fmt.allocPrint(allocator, "{s}{s}", .{ existing, t.text });
                        } else {
                            text_content = t.text;
                        }
                    },
                    .tool_call => |tc| {
                        // Stringify the JsonValue input
                        const input_str = try tc.input.stringify(allocator);
                        try tool_calls.append(allocator, .{
                            .id = tc.tool_call_id,
                            .type = "function",
                            .function = .{
                                .name = tc.tool_name,
                                .arguments = input_str,
                            },
                        });
                    },
                    else => {}, // Skip other parts for now
                }
            }

            return .{
                .role = "assistant",
                .content = if (text_content) |t| .{ .text = t } else null,
                .tool_calls = if (tool_calls.items.len > 0) try tool_calls.toOwnedSlice(allocator) else null,
            };
        },
        .tool => unreachable, // Handled by the caller, as it can take several messages
    }
}

fn convertToolResult(
    allocator: std.mem.Allocator,
    part: lm.language_model_v3_prompt.ToolResultPart,
    warnings: *std.ArrayList(shared.SharedV3Warning),
) !api.OpenAIChatRequest.RequestMessage {
    const output_text = switch (part.output) {
        .text => |t| t.value,
        .json => |j| try j.value.stringify(allocator),
        .error_text => |e| e.value,
        .error_json => |e| try e.value.stringify(allocator),
        .execution_denied => |d| d.reason orelse "Execution denied",
        .content => |items| blk: {
            var text = std.ArrayList(u8).empty;
            for (items) |item| switch (item) {
                .text => |t| try text.appendSlice(allocator, t.text),
                else => try warnings.append(allocator, shared.SharedV3Warning.unsupportedFeature("tool result content", @tagName(item))),
            };
            break :blk try text.toOwnedSlice(allocator);
        },
    };
    return .{
        .role = "tool",
        .content = .{ .text = output_text },
        .tool_call_id = part.tool_call_id,
    };
}

fn convertUserPart(allocator: std.mem.Allocator, part: lm.language_model_v3_prompt.UserPart) !api.OpenAIChatRequest.ContentPart {
    switch (part) {
        .text => |t| {
            return .{
                .text = .{
                    .text = t.text,
                },
            };
        },
        .file => |f| {
            // Only images have a content part in this API
            if (!std.mem.startsWith(u8, f.media_type, "image/")) return error.UnsupportedFileType;
            const media_type = if (std.mem.eql(u8, f.media_type, "image/*")) "image/jpeg" else f.media_type;
            const data_url = switch (f.data) {
                .url => |u| u,
                .base64 => |b64| try std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ media_type, b64 }),
                .binary => |bytes| try std.fmt.allocPrint(allocator, "data:{s};base64,{b64}", .{ media_type, bytes }),
            };

            return .{
                .image_url = .{
                    .image_url = .{
                        .url = data_url,
                    },
                },
            };
        },
    }
}

/// Free the converted result
pub fn freeConvertResult(allocator: std.mem.Allocator, result: *ConvertResult) void {
    if (result._arena) |arena| arena.deinit();
    allocator.free(result.messages);
    allocator.free(result.warnings);
}

test "convertToOpenAIChatMessages system message" {
    const allocator = std.testing.allocator;

    var messages: [1]lm.LanguageModelV3Message = .{
        .{
            .role = .system,
            .content = .{ .system = "You are helpful." },
        },
    };

    var result = try convertToOpenAIChatMessages(allocator, .{
        .prompt = &messages,
        .system_message_mode = .system,
    });
    defer freeConvertResult(allocator, &result);

    try std.testing.expectEqual(@as(usize, 1), result.messages.len);
    try std.testing.expectEqualStrings("system", result.messages[0].role);
}

test "convertToOpenAIChatMessages remove system" {
    const allocator = std.testing.allocator;

    var messages: [1]lm.LanguageModelV3Message = .{
        .{
            .role = .system,
            .content = .{ .system = "You are helpful." },
        },
    };

    var result = try convertToOpenAIChatMessages(allocator, .{
        .prompt = &messages,
        .system_message_mode = .remove,
    });
    defer freeConvertResult(allocator, &result);

    try std.testing.expectEqual(@as(usize, 0), result.messages.len);
}

test "freeConvertResult releases multipart data, joined text and serialized calls" {
    const messages = [_]lm.LanguageModelV3Message{
        .{ .role = .user, .content = .{ .user = &.{
            .{ .text = .{ .text = "Describe" } },
            .{ .file = .{ .media_type = "image/png", .data = .{ .binary = "abc" } } },
        } } },
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .text = .{ .text = "a" } },
            .{ .text = .{ .text = "b" } },
            .{ .text = .{ .text = "c" } },
            .{ .tool_call = .{ .tool_call_id = "id", .tool_name = "count", .input = .{ .integer = 7 } } },
        } } },
    };
    var result = try convertToOpenAIChatMessages(std.testing.allocator, .{ .prompt = &messages });
    defer freeConvertResult(std.testing.allocator, &result);
    try std.testing.expectEqualStrings("abc", result.messages[1].content.?.text);
    try std.testing.expectEqualStrings("7", result.messages[1].tool_calls.?[0].function.arguments.?);
}

test "conversion rolls back earlier buffers on an unsupported file" {
    const messages = [_]lm.LanguageModelV3Message{.{
        .role = .user,
        .content = .{ .user = &.{
            .{ .file = .{ .media_type = "image/png", .data = .{ .binary = "abc" } } },
            .{ .file = .{ .media_type = "application/pdf", .data = .{ .binary = "pdf" } } },
        } },
    }};
    try std.testing.expectError(error.UnsupportedFileType, convertToOpenAIChatMessages(std.testing.allocator, .{ .prompt = &messages }));
}
