const std = @import("std");
const lm = @import("provider").language_model;
const shared = @import("provider").shared;
const api = @import("anthropic-messages-api.zig");

/// Options for converting messages
pub const ConvertOptions = struct {
    /// The prompt to convert
    prompt: lm.LanguageModelV3Prompt,

    /// Whether to send reasoning content
    send_reasoning: bool = true,
};

/// Result of converting messages
pub const ConvertResult = struct {
    /// System content
    system: ?[]api.AnthropicMessagesRequest.SystemContent,

    /// The converted messages
    messages: []api.AnthropicMessagesRequest.RequestMessage,

    /// Any warnings generated during conversion
    warnings: []shared.SharedV3Warning,

    /// Beta features used
    betas: std.StringHashMap(void),

    /// Owns converted arrays and encoded image data, including partial output on failure.
    _arena: ?std.heap.ArenaAllocator = null,
};

/// Convert language model prompt to Anthropic messages format
pub fn convertToAnthropicMessagesPrompt(
    backing: std.mem.Allocator,
    options: ConvertOptions,
) !ConvertResult {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var messages = std.ArrayList(api.AnthropicMessagesRequest.RequestMessage).empty;
    var warnings = std.ArrayList(shared.SharedV3Warning).empty;
    var system_content = std.ArrayList(api.AnthropicMessagesRequest.SystemContent).empty;
    defer system_content.deinit(allocator);

    for (options.prompt) |msg| {
        switch (msg.role) {
            .system => {
                if (msg.content.system.len == 0) continue;
                try system_content.append(allocator, .{
                    .type = "text",
                    .text = msg.content.system,
                });
            },
            .user => {
                // Convert user message
                var content_parts = std.ArrayList(api.AnthropicMessagesRequest.MessageContent).empty;

                for (msg.content.user) |part| {
                    switch (part) {
                        .text => |t| {
                            if (t.text.len == 0) continue; // The API rejects empty text
                            try content_parts.append(allocator, .{
                                .text = .{
                                    .type = "text",
                                    .text = t.text,
                                },
                            });
                        },
                        .file => |f| {
                            // The request type can only represent inline images.
                            if (!std.mem.startsWith(u8, f.media_type, "image/")) return error.UnsupportedMediaType;
                            const data = switch (f.data) {
                                .base64 => |encoded| encoded,
                                else => (try f.data.getBase64(allocator)) orelse return error.UnsupportedImageUrl,
                            };
                            try content_parts.append(allocator, .{
                                .image = .{ .source = .{
                                    .type = "base64",
                                    .media_type = f.media_type,
                                    .data = data,
                                } },
                            });
                        },
                    }
                }

                if (content_parts.items.len == 0) continue;
                try messages.append(allocator, .{
                    .role = "user",
                    .content = try content_parts.toOwnedSlice(allocator),
                });
            },
            .assistant => {
                // Convert assistant message
                var content_parts = std.ArrayList(api.AnthropicMessagesRequest.MessageContent).empty;

                for (msg.content.assistant) |part| {
                    switch (part) {
                        .text => |t| {
                            if (t.text.len == 0) continue; // The API rejects empty text
                            try content_parts.append(allocator, .{
                                .text = .{
                                    .type = "text",
                                    .text = t.text,
                                },
                            });
                        },
                        .tool_call => |tc| {
                            // Sent as `tool_use`, the API would expect a result from the caller
                            if (tc.provider_executed) {
                                try warnings.append(allocator, shared.SharedV3Warning.unsupportedFeature(
                                    "provider-executed tool calls in the prompt",
                                    "left out of the request",
                                ));
                                continue;
                            }
                            try content_parts.append(allocator, .{
                                .tool_use = .{
                                    .type = "tool_use",
                                    .id = tc.tool_call_id,
                                    .name = tc.tool_name,
                                    .input = tc.input,
                                },
                            });
                        },
                        .reasoning => |r| {
                            if (options.send_reasoning and r.text.len > 0) {
                                // Reasoning is sent as text with special handling
                                try content_parts.append(allocator, .{
                                    .text = .{
                                        .type = "text",
                                        .text = r.text,
                                    },
                                });
                            }
                        },
                        else => try warnings.append(allocator, shared.SharedV3Warning.unsupportedFeature(
                            @tagName(part),
                            "left out of the request",
                        )),
                    }
                }

                // The API rejects a message without content
                if (content_parts.items.len == 0) continue;
                try messages.append(allocator, .{
                    .role = "assistant",
                    .content = try content_parts.toOwnedSlice(allocator),
                });
            },
            .tool => {
                // Convert tool result message
                var content_parts = std.ArrayList(api.AnthropicMessagesRequest.MessageContent).empty;

                for (msg.content.tool) |part| {
                    const output_text = switch (part.output) {
                        .text => |t| t.value,
                        .json => |j| try j.value.stringify(allocator),
                        .error_text => |e| e.value,
                        .error_json => |e| try e.value.stringify(allocator),
                        .execution_denied => |d| d.reason orelse "Execution denied",
                        .content => "Content output not yet supported",
                    };

                    try content_parts.append(allocator, .{
                        .tool_result = .{
                            .type = "tool_result",
                            .tool_use_id = part.tool_call_id,
                            .content = output_text,
                            .is_error = switch (part.output) {
                                .error_text, .error_json, .execution_denied => true,
                                else => null,
                            },
                        },
                    });
                }

                if (content_parts.items.len == 0) continue;
                try messages.append(allocator, .{
                    .role = "user",
                    .content = try content_parts.toOwnedSlice(allocator),
                });
            },
        }
    }

    var result = ConvertResult{
        .messages = try messages.toOwnedSlice(allocator),
        .warnings = try warnings.toOwnedSlice(allocator),
        .betas = std.StringHashMap(void).init(backing),
        .system = if (system_content.items.len == 0) null else try system_content.toOwnedSlice(allocator),
    };
    result._arena = arena;
    return result;
}

/// Free the converted result
pub fn freeConvertResult(allocator: std.mem.Allocator, result: *ConvertResult) void {
    result.betas.deinit();
    if (result._arena) |arena| {
        arena.deinit();
        return;
    }
    if (result.system) |sys| {
        allocator.free(sys);
    }
    for (result.messages) |msg| {
        allocator.free(msg.content);
    }
    allocator.free(result.messages);
    allocator.free(result.warnings);
}

test "convertToAnthropicMessagesPrompt system message" {
    const allocator = std.testing.allocator;

    var messages: [1]lm.LanguageModelV3Message = .{
        .{
            .role = .system,
            .content = .{ .system = "You are helpful." },
        },
    };

    var result = try convertToAnthropicMessagesPrompt(allocator, .{
        .prompt = &messages,
    });
    defer freeConvertResult(allocator, &result);

    try std.testing.expect(result.system != null);
    try std.testing.expectEqual(@as(usize, 1), result.system.?.len);
    try std.testing.expectEqualStrings("You are helpful.", result.system.?[0].text);
    try std.testing.expectEqual(@as(usize, 0), result.messages.len);
}

test "convertToAnthropicMessagesPrompt preserves multiple system messages and user order" {
    const allocator = std.testing.allocator;
    const messages = [_]lm.LanguageModelV3Message{
        .{ .role = .system, .content = .{ .system = "First instruction." } },
        .{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = "Question one." } }} } },
        .{ .role = .system, .content = .{ .system = "Second instruction." } },
        .{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = "Question two." } }} } },
    };

    var result = try convertToAnthropicMessagesPrompt(allocator, .{ .prompt = &messages });
    defer freeConvertResult(allocator, &result);

    try std.testing.expect(result.system != null);
    try std.testing.expectEqual(@as(usize, 2), result.system.?.len);
    try std.testing.expectEqualStrings("First instruction.", result.system.?[0].text);
    try std.testing.expectEqualStrings("Second instruction.", result.system.?[1].text);
    try std.testing.expectEqual(@as(usize, 2), result.messages.len);
    try std.testing.expectEqualStrings("Question one.", result.messages[0].content[0].text.text);
    try std.testing.expectEqualStrings("Question two.", result.messages[1].content[0].text.text);
}

test "convertToAnthropicMessagesPrompt omits empty text" {
    const allocator = std.testing.allocator;
    const messages = [_]lm.LanguageModelV3Message{
        .{ .role = .user, .content = .{ .user = &.{
            .{ .text = .{ .text = "" } },
            .{ .text = .{ .text = "Question." } },
        } } },
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .text = .{ .text = "" } },
        } } },
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .reasoning = .{ .text = "" } },
            .{ .text = .{ .text = "" } },
            .{ .tool_call = .{ .tool_call_id = "toolu_1", .tool_name = "lookup", .input = .{ .object = .init(allocator) } } },
        } } },
    };

    var result = try convertToAnthropicMessagesPrompt(allocator, .{ .prompt = &messages });
    defer freeConvertResult(allocator, &result);

    try std.testing.expectEqual(2, result.messages.len);
    try std.testing.expectEqual(1, result.messages[0].content.len);
    try std.testing.expectEqualStrings("Question.", result.messages[0].content[0].text.text);
    try std.testing.expectEqual(1, result.messages[1].content.len);
    try std.testing.expectEqualStrings("toolu_1", result.messages[1].content[0].tool_use.id);
    try std.testing.expectEqual(0, result.warnings.len);
}

test "convertToAnthropicMessagesPrompt warns about unsupported assistant parts" {
    const allocator = std.testing.allocator;
    const Content = @FieldType(lm.LanguageModelV3Message, "content");
    const AssistantPart = std.meta.Elem(@FieldType(Content, "assistant"));
    inline for (comptime std.meta.fieldNames(AssistantPart)) |name| {
        const supported = comptime (std.mem.eql(u8, name, "text") or
            std.mem.eql(u8, name, "tool_call") or
            std.mem.eql(u8, name, "reasoning"));
        if (supported) continue;

        // Only the tag is read, so the payload can stay undefined
        const parts = [_]AssistantPart{@unionInit(AssistantPart, name, undefined)};
        const messages = [_]lm.LanguageModelV3Message{
            .{ .role = .assistant, .content = .{ .assistant = &parts } },
        };
        var result = try convertToAnthropicMessagesPrompt(allocator, .{ .prompt = &messages });
        defer freeConvertResult(allocator, &result);
        try std.testing.expectEqual(1, result.warnings.len);
        try std.testing.expectEqual(0, result.messages.len);
    }
}

test "convertToAnthropicMessagesPrompt omits absent system content" {
    const allocator = std.testing.allocator;
    var result = try convertToAnthropicMessagesPrompt(allocator, .{ .prompt = &.{} });
    defer freeConvertResult(allocator, &result);
    try std.testing.expect(result.system == null);
}

test "Anthropic converts binary images and preserves existing base64" {
    const allocator = std.testing.allocator;
    const messages = [_]lm.LanguageModelV3Message{.{
        .role = .user,
        .content = .{ .user = &.{
            .{ .file = .{ .media_type = "image/png", .data = .{ .binary = "\x00\xff" } } },
            .{ .file = .{ .media_type = "image/jpeg", .data = .{ .base64 = "YWJj" } } },
        } },
    }};
    var result = try convertToAnthropicMessagesPrompt(allocator, .{ .prompt = &messages });
    defer freeConvertResult(allocator, &result);
    const content = result.messages[0].content;
    try std.testing.expectEqual(2, content.len);
    try std.testing.expectEqualStrings("AP8=", content[0].image.source.data);
    try std.testing.expectEqualStrings("YWJj", content[1].image.source.data);
    const encoded = try std.json.Stringify.valueAlloc(allocator, content, .{});
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"type\":\"base64\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"data\":\"AP8=\"") != null);
}

test "Anthropic rejects unrepresentable URL images and documents without losing earlier allocations" {
    const Part = lm.language_model_v3_prompt.UserPart;
    const unsupported = [_]Part{
        .{ .file = .{ .media_type = "image/png", .data = .{ .url = "https://example.com/image" } } },
        .{ .file = .{ .media_type = "application/pdf", .data = .{ .binary = "pdf" } } },
    };
    for (unsupported) |part| {
        const messages = [_]lm.LanguageModelV3Message{.{
            .role = .user,
            .content = .{ .user = &.{
                .{ .file = .{ .media_type = "image/png", .data = .{ .binary = "first" } } },
                part,
            } },
        }};
        const expected = if (part.file.data == .url) error.UnsupportedImageUrl else error.UnsupportedMediaType;
        try std.testing.expectError(expected, convertToAnthropicMessagesPrompt(std.testing.allocator, .{ .prompt = &messages }));
    }
}

test "Anthropic omits empty blocks and turns while preserving actual content" {
    const allocator = std.testing.allocator;
    const messages = [_]lm.LanguageModelV3Message{
        .{ .role = .system, .content = .{ .system = "" } },
        .{ .role = .user, .content = .{ .user = &.{} } },
        .{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = "" } }} } },
        .{ .role = .system, .content = .{ .system = "Keep me." } },
        .{ .role = .tool, .content = .{ .tool = &.{} } },
        .{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = "Question" } }} } },
    };
    var result = try convertToAnthropicMessagesPrompt(allocator, .{ .prompt = &messages });
    defer freeConvertResult(allocator, &result);

    try std.testing.expectEqual(1, result.messages.len);
    try std.testing.expectEqualStrings("Question", result.messages[0].content[0].text.text);
    try std.testing.expectEqual(1, result.system.?.len);
    try std.testing.expectEqualStrings("Keep me.", result.system.?[0].text);
}
