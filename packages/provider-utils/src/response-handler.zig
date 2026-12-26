const std = @import("std");
const http_client = @import("http/client.zig");
const json_value = @import("provider").json_value;
const errors = @import("provider").errors;

/// Response handler function type
/// Takes response information and returns a processed result
pub fn ResponseHandler(comptime T: type) type {
    return struct {
        handler_fn: *const fn (
            response: HandlerInput,
            allocator: std.mem.Allocator,
        ) HandlerResult(T),
    };
}

/// Input to response handlers
pub const HandlerInput = struct {
    url: []const u8,
    request_body_values: ?json_value.JsonValue,
    status_code: u16,
    headers: []const http_client.HttpClient.Header,
    body: []const u8,
};

/// Result from a response handler
pub fn HandlerResult(comptime T: type) type {
    return union(enum) {
        success: SuccessResult(T),
        failure: errors.ApiCallError,
    };
}

/// Successful handler result
pub fn SuccessResult(comptime T: type) type {
    return struct {
        value: T,
        raw_value: ?json_value.JsonValue = null,
        response_headers: ?[]const http_client.HttpClient.Header = null,
    };
}

/// Create a JSON error response handler
/// Parsed data is allocated from the handler allocator, which should be an arena.
pub fn createJsonErrorResponseHandler(
    comptime ErrorSchema: type,
    comptime errorToMessage: fn (ErrorSchema) []const u8,
    comptime isRetryable: ?fn (u16, ?ErrorSchema) bool,
) ResponseHandler(errors.ApiCallError) {
    return .{
        .handler_fn = struct {
            fn handle(
                input: HandlerInput,
                allocator: std.mem.Allocator,
            ) HandlerResult(errors.ApiCallError) {
                // Handle empty response body
                if (input.body.len == 0 or std.mem.trim(u8, input.body, " \t\n\r").len == 0) {
                    const retryable: ?bool = if (isRetryable) |r| r(input.status_code, null) else null;
                    return .{
                        .success = .{
                            .value = errors.ApiCallError.init(.{
                                .message = "Empty error response",
                                .url = input.url,
                                .status_code = input.status_code,
                                .response_body = input.body,
                                .is_retryable = retryable,
                            }),
                        },
                    };
                }

                // Try to parse as JSON
                const parsed = std.json.parseFromSliceLeaky(ErrorSchema, allocator, input.body, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch {
                    const retryable: ?bool = if (isRetryable) |r| r(input.status_code, null) else null;
                    return .{
                        .success = .{
                            .value = errors.ApiCallError.init(.{
                                .message = "Failed to parse error response",
                                .url = input.url,
                                .status_code = input.status_code,
                                .response_body = input.body,
                                .is_retryable = retryable,
                            }),
                        },
                    };
                };

                const retryable: ?bool = if (isRetryable) |r| r(input.status_code, parsed) else null;
                return .{
                    .success = .{
                        .value = errors.ApiCallError.init(.{
                            .message = errorToMessage(parsed),
                            .url = input.url,
                            .status_code = input.status_code,
                            .response_body = input.body,
                            .is_retryable = retryable,
                        }),
                    },
                };
            }
        }.handle,
    };
}

/// Create a JSON response handler
/// Parsed data is allocated from the handler allocator, which should be an arena.
pub fn createJsonResponseHandler(
    comptime T: type,
) ResponseHandler(T) {
    return .{
        .handler_fn = struct {
            fn handle(
                input: HandlerInput,
                allocator: std.mem.Allocator,
            ) HandlerResult(T) {
                const value = std.json.parseFromSliceLeaky(T, allocator, input.body, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch |err| {
                    return .{
                        .failure = errors.ApiCallError.init(.{
                            .message = if (err == error.OutOfMemory) "Out of memory" else "Invalid JSON response",
                            .url = input.url,
                            .status_code = input.status_code,
                            .response_body = input.body,
                        }),
                    };
                };
                return .{
                    .success = .{
                        .value = value,
                        .response_headers = input.headers,
                    },
                };
            }
        }.handle,
    };
}

/// Create a binary response handler
pub fn createBinaryResponseHandler() ResponseHandler([]const u8) {
    return .{
        .handler_fn = struct {
            fn handle(
                input: HandlerInput,
                allocator: std.mem.Allocator,
            ) HandlerResult([]const u8) {
                _ = allocator;
                if (input.body.len == 0) {
                    return .{
                        .failure = errors.ApiCallError.init(.{
                            .message = "Response body is empty",
                            .url = input.url,
                            .status_code = input.status_code,
                        }),
                    };
                }

                return .{
                    .success = .{
                        .value = input.body,
                        .response_headers = input.headers,
                    },
                };
            }
        }.handle,
    };
}

/// Create a status code error response handler
pub fn createStatusCodeErrorResponseHandler() ResponseHandler(errors.ApiCallError) {
    return .{
        .handler_fn = struct {
            fn handle(
                input: HandlerInput,
                allocator: std.mem.Allocator,
            ) HandlerResult(errors.ApiCallError) {
                _ = allocator;
                return .{
                    .success = .{
                        .value = errors.ApiCallError.init(.{
                            .message = "HTTP error",
                            .url = input.url,
                            .status_code = input.status_code,
                            .response_body = input.body,
                        }),
                    },
                };
            }
        }.handle,
    };
}

test "createBinaryResponseHandler" {
    const handler = createBinaryResponseHandler();

    const result = handler.handler_fn(.{
        .url = "https://api.example.com",
        .request_body_values = null,
        .status_code = 200,
        .headers = &.{},
        .body = "binary data",
    }, std.testing.allocator);

    switch (result) {
        .success => |s| {
            try std.testing.expectEqualStrings("binary data", s.value);
        },
        .failure => unreachable,
    }
}

test "createBinaryResponseHandler empty body" {
    const handler = createBinaryResponseHandler();

    const result = handler.handler_fn(.{
        .url = "https://api.example.com",
        .request_body_values = null,
        .status_code = 200,
        .headers = &.{},
        .body = "",
    }, std.testing.allocator);

    switch (result) {
        .success => unreachable,
        .failure => |err| {
            try std.testing.expectEqualStrings("Response body is empty", err.message());
        },
    }
}

test "createJsonResponseHandler returns the typed value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const handler = createJsonResponseHandler(struct { name: []const u8 });
    const input: HandlerInput = .{
        .url = "https://api.example.com",
        .request_body_values = null,
        .status_code = 200,
        .headers = &.{},
        .body = "{\"name\":\"Ada\",\"new\":true}",
    };
    try std.testing.expectEqualStrings("Ada", handler.handler_fn(input, arena.allocator()).success.value.name);

    var malformed = input;
    malformed.body = "{\"name\":";
    try std.testing.expectEqualStrings("Invalid JSON response", handler.handler_fn(malformed, arena.allocator()).failure.message());
}

test "createJsonErrorResponseHandler reads the error body" {
    const Body = struct { @"error": struct { message: []const u8 } };
    const Message = struct {
        fn get(body: Body) []const u8 {
            return body.@"error".message;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const handler = createJsonErrorResponseHandler(Body, Message.get, null);
    const result = handler.handler_fn(.{
        .url = "https://api.example.com",
        .request_body_values = null,
        .status_code = 429,
        .headers = &.{},
        .body = "{\"error\":{\"message\":\"slow down\"}}",
    }, arena.allocator());
    const api_error = result.success.value;
    try std.testing.expectEqualStrings("slow down", api_error.message());
    try std.testing.expect(api_error.info.context.?.api_call.is_retryable);
}
