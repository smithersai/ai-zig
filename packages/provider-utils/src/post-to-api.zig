const std = @import("std");
const http_client = @import("http/client.zig");
const json_value = @import("provider").json_value;
const errors = @import("provider").errors;

/// Options for posting JSON to an API
pub const PostJsonToApiOptions = struct {
    url: []const u8,
    headers: ?[]const http_client.HttpClient.Header = null,
    body: json_value.JsonValue,
    abort_signal: ?*std.Io.Event = null,
    timeout_ms: ?u64 = null,
    /// Maximum allowed response body size in bytes. null = no limit.
    max_response_size: ?usize = null,
};

/// Options for posting raw data to an API
pub const PostToApiOptions = struct {
    url: []const u8,
    headers: ?[]const http_client.HttpClient.Header = null,
    body: []const u8,
    body_values: ?json_value.JsonValue = null,
    abort_signal: ?*std.Io.Event = null,
    timeout_ms: ?u64 = null,
    /// Maximum allowed response body size in bytes. null = no limit.
    max_response_size: ?usize = null,
};

/// Result of an API call
pub const ApiResponse = struct {
    body: []const u8,
    headers: []const http_client.HttpClient.Header,
    status_code: u16,
    raw_value: ?json_value.JsonValue = null,
};

/// API call error with extended information
pub const ApiError = struct {
    info: errors.ApiCallError,
};

/// Callbacks for API responses
pub const ApiCallbacks = struct {
    on_success: *const fn (ctx: ?*anyopaque, response: ApiResponse) void,
    on_error: *const fn (ctx: ?*anyopaque, err: ApiError) void,
    ctx: ?*anyopaque = null,
};

/// The custom headers, after a JSON Content-Type unless they set their own
fn jsonHeaders(
    allocator: std.mem.Allocator,
    custom_headers: ?[]const http_client.HttpClient.Header,
) !std.ArrayList(http_client.HttpClient.Header) {
    const custom = custom_headers orelse &.{};
    var headers = std.ArrayList(http_client.HttpClient.Header).empty;
    errdefer headers.deinit(allocator);
    for (custom) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Content-Type")) break;
    } else {
        try headers.append(allocator, .{ .name = "Content-Type", .value = "application/json" });
    }
    try headers.appendSlice(allocator, custom);
    return headers;
}

/// Post JSON data to an API endpoint
pub fn postJsonToApi(
    client: http_client.HttpClient,
    options: PostJsonToApiOptions,
    allocator: std.mem.Allocator,
    callbacks: ApiCallbacks,
) void {
    // Serialize the JSON body
    const body = options.body.stringify(allocator) catch {
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to serialize JSON body",
                .url = options.url,
            }),
        });
        return;
    };

    // A custom Content-Type replaces the default
    var headers_list = jsonHeaders(allocator, options.headers) catch {
        allocator.free(body);
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to allocate headers",
                .url = options.url,
            }),
        });
        return;
    };
    defer headers_list.deinit(allocator);

    // Create context for callbacks
    const CallbackContext = struct {
        original_callbacks: ApiCallbacks,
        url: []const u8,
        body_values: json_value.JsonValue,
        body_string: []const u8,
        allocator: std.mem.Allocator,
        max_response_size: ?usize,
    };

    const ctx = allocator.create(CallbackContext) catch {
        allocator.free(body);
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to allocate callback context",
                .url = options.url,
            }),
        });
        return;
    };
    ctx.* = .{
        .original_callbacks = callbacks,
        .url = options.url,
        .body_values = options.body,
        .body_string = body,
        .allocator = allocator,
        .max_response_size = options.max_response_size,
    };

    // Make the request
    client.request(
        .{
            .method = .POST,
            .url = options.url,
            .headers = headers_list.items,
            .body = body,
            .timeout_ms = options.timeout_ms,
            .abort_signal = options.abort_signal,
            .max_response_size = options.max_response_size,
        },
        allocator,
        struct {
            fn onResponse(context: ?*anyopaque, response: http_client.HttpClient.Response) void {
                const c: *CallbackContext = @ptrCast(@alignCast(context));
                defer {
                    c.allocator.free(c.body_string);
                    c.allocator.destroy(c);
                }

                // Check response size limit
                if (c.max_response_size) |max_size| {
                    if (response.body.len > max_size) {
                        c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                            .info = errors.ApiCallError.init(.{
                                .message = "Response body exceeds maximum allowed size",
                                .url = c.url,
                                .status_code = response.status_code,
                            }),
                        });
                        return;
                    }
                }

                if (response.isSuccess()) {
                    c.original_callbacks.on_success(c.original_callbacks.ctx, .{
                        .body = response.body,
                        .headers = response.headers,
                        .status_code = response.status_code,
                    });
                } else {
                    c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                        .info = errors.ApiCallError.init(.{
                            .message = "API call failed",
                            .url = c.url,
                            .status_code = response.status_code,
                            .response_body = response.body,
                        }),
                    });
                }
            }
        }.onResponse,
        struct {
            fn onError(context: ?*anyopaque, err: http_client.HttpClient.HttpError) void {
                const c: *CallbackContext = @ptrCast(@alignCast(context));
                defer {
                    c.allocator.free(c.body_string);
                    c.allocator.destroy(c);
                }
                c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                    .info = errors.ApiCallError.init(.{
                        .message = err.message,
                        .url = c.url,
                        .status_code = err.status_code,
                        .is_retryable = err.isRetryable(),
                    }),
                });
            }
        }.onError,
        ctx,
    );
}

/// Post raw data to an API endpoint
pub fn postToApi(
    client: http_client.HttpClient,
    options: PostToApiOptions,
    allocator: std.mem.Allocator,
    callbacks: ApiCallbacks,
) void {
    // Build headers list
    var headers_list = std.ArrayList(http_client.HttpClient.Header).empty;
    defer headers_list.deinit(allocator);

    // Add custom headers
    if (options.headers) |custom_headers| {
        for (custom_headers) |h| {
            headers_list.append(allocator, h) catch {
                callbacks.on_error(callbacks.ctx, .{
                    .info = errors.ApiCallError.init(.{
                        .message = "Failed to append header to request",
                        .url = options.url,
                    }),
                });
                return;
            };
        }
    }

    // Create context for callbacks
    const CallbackContext = struct {
        original_callbacks: ApiCallbacks,
        url: []const u8,
        allocator: std.mem.Allocator,
        max_response_size: ?usize,
    };

    const ctx = allocator.create(CallbackContext) catch {
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to allocate callback context",
                .url = options.url,
            }),
        });
        return;
    };
    ctx.* = .{
        .original_callbacks = callbacks,
        .url = options.url,
        .allocator = allocator,
        .max_response_size = options.max_response_size,
    };

    // Make the request
    client.request(
        .{
            .method = .POST,
            .url = options.url,
            .headers = headers_list.items,
            .body = options.body,
            .timeout_ms = options.timeout_ms,
            .abort_signal = options.abort_signal,
            .max_response_size = options.max_response_size,
        },
        allocator,
        struct {
            fn onResponse(context: ?*anyopaque, response: http_client.HttpClient.Response) void {
                const c: *CallbackContext = @ptrCast(@alignCast(context));
                defer c.allocator.destroy(c);

                // Check response size limit
                if (c.max_response_size) |max_size| {
                    if (response.body.len > max_size) {
                        c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                            .info = errors.ApiCallError.init(.{
                                .message = "Response body exceeds maximum allowed size",
                                .url = c.url,
                                .status_code = response.status_code,
                            }),
                        });
                        return;
                    }
                }

                if (response.isSuccess()) {
                    c.original_callbacks.on_success(c.original_callbacks.ctx, .{
                        .body = response.body,
                        .headers = response.headers,
                        .status_code = response.status_code,
                    });
                } else {
                    c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                        .info = errors.ApiCallError.init(.{
                            .message = "API call failed",
                            .url = c.url,
                            .status_code = response.status_code,
                            .response_body = response.body,
                        }),
                    });
                }
            }
        }.onResponse,
        struct {
            fn onError(context: ?*anyopaque, err: http_client.HttpClient.HttpError) void {
                const c: *CallbackContext = @ptrCast(@alignCast(context));
                defer c.allocator.destroy(c);
                c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                    .info = errors.ApiCallError.init(.{
                        .message = err.message,
                        .url = c.url,
                        .status_code = err.status_code,
                        .is_retryable = err.isRetryable(),
                    }),
                });
            }
        }.onError,
        ctx,
    );
}

/// Streaming API callbacks
pub const StreamingApiCallbacks = struct {
    on_headers: ?*const fn (ctx: ?*anyopaque, status_code: u16, headers: []const http_client.HttpClient.Header) void = null,
    on_chunk: *const fn (ctx: ?*anyopaque, chunk: []const u8) void,
    on_complete: *const fn (ctx: ?*anyopaque) void,
    on_error: *const fn (ctx: ?*anyopaque, err: ApiError) void,
    ctx: ?*anyopaque = null,
};

/// Post JSON data to an API endpoint with streaming response
pub fn postJsonToApiStreaming(
    client: http_client.HttpClient,
    options: PostJsonToApiOptions,
    allocator: std.mem.Allocator,
    callbacks: StreamingApiCallbacks,
) void {
    // Serialize the JSON body
    const body = options.body.stringify(allocator) catch {
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to serialize JSON body",
                .url = options.url,
            }),
        });
        return;
    };

    // A custom Content-Type replaces the default
    var headers_list = jsonHeaders(allocator, options.headers) catch {
        allocator.free(body);
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to allocate headers",
                .url = options.url,
            }),
        });
        return;
    };
    defer headers_list.deinit(allocator);

    // Create context for callbacks
    const CallbackContext = struct {
        original_callbacks: StreamingApiCallbacks,
        url: []const u8,
        body_string: []const u8,
        allocator: std.mem.Allocator,
        remaining: ?usize,
        exceeded: bool = false,
    };

    const ctx = allocator.create(CallbackContext) catch {
        allocator.free(body);
        callbacks.on_error(callbacks.ctx, .{
            .info = errors.ApiCallError.init(.{
                .message = "Failed to allocate callback context",
                .url = options.url,
            }),
        });
        return;
    };
    ctx.* = .{
        .original_callbacks = callbacks,
        .url = options.url,
        .body_string = body,
        .allocator = allocator,
        .remaining = options.max_response_size,
    };

    // Make the streaming request
    client.requestStreaming(
        .{
            .method = .POST,
            .url = options.url,
            .headers = headers_list.items,
            .body = body,
            .timeout_ms = options.timeout_ms,
            .abort_signal = options.abort_signal,
            .max_response_size = options.max_response_size,
        },
        allocator,
        .{
            .on_headers = if (callbacks.on_headers != null)
                struct {
                    fn onHeaders(context: ?*anyopaque, status: u16, hdrs: []const http_client.HttpClient.Header) void {
                        const c: *CallbackContext = @ptrCast(@alignCast(context));
                        if (c.original_callbacks.on_headers) |on_hdrs| {
                            on_hdrs(c.original_callbacks.ctx, status, hdrs);
                        }
                    }
                }.onHeaders
            else
                null,
            .on_chunk = struct {
                fn onChunk(context: ?*anyopaque, chunk: []const u8) void {
                    const c: *CallbackContext = @ptrCast(@alignCast(context));
                    // Custom transports may ignore the requested limit. Suppress all
                    // later chunks and report one error when the transport terminates.
                    if (c.exceeded) return;
                    if (c.remaining) |*remaining| {
                        if (chunk.len > remaining.*) {
                            c.exceeded = true;
                            return;
                        }
                        remaining.* -= chunk.len;
                    }
                    c.original_callbacks.on_chunk(c.original_callbacks.ctx, chunk);
                }
            }.onChunk,
            .on_complete = struct {
                fn onComplete(context: ?*anyopaque) void {
                    const c: *CallbackContext = @ptrCast(@alignCast(context));
                    defer {
                        c.allocator.free(c.body_string);
                        c.allocator.destroy(c);
                    }
                    if (c.exceeded) {
                        c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                            .info = errors.ApiCallError.init(.{
                                .message = "Response body exceeds maximum allowed size",
                                .url = c.url,
                            }),
                        });
                        return;
                    }
                    c.original_callbacks.on_complete(c.original_callbacks.ctx);
                }
            }.onComplete,
            .on_error = struct {
                fn onError(context: ?*anyopaque, err: http_client.HttpClient.HttpError) void {
                    const c: *CallbackContext = @ptrCast(@alignCast(context));
                    defer {
                        c.allocator.free(c.body_string);
                        c.allocator.destroy(c);
                    }
                    c.original_callbacks.on_error(c.original_callbacks.ctx, .{
                        .info = errors.ApiCallError.init(.{
                            .message = err.message,
                            .url = c.url,
                            .status_code = err.status_code,
                            .is_retryable = err.isRetryable(),
                        }),
                    });
                }
            }.onError,
            .ctx = ctx,
        },
    );
}

// ============================================================================
// Tests
// ============================================================================

const mock_client_mod = @import("http/mock-client.zig");

test "rejects response exceeding max size" {
    const allocator = std.testing.allocator;

    var mock = mock_client_mod.MockHttpClient.init(allocator);
    defer mock.deinit();

    // Create a response body larger than the limit
    const large_body = &@as([1024]u8, @splat('x')); // 1KB body
    mock.setResponse(.{
        .status_code = 200,
        .body = large_body,
    });

    var error_received = false;
    var error_message: []const u8 = "";

    const TestCtx = struct {
        error_received: *bool,
        error_message: *[]const u8,
    };

    var test_ctx = TestCtx{
        .error_received = &error_received,
        .error_message = &error_message,
    };

    postToApi(
        mock.asInterface(),
        .{
            .url = "https://api.example.com/test",
            .body = "{}",
            .max_response_size = 512, // Limit to 512 bytes
        },
        allocator,
        .{
            .on_success = struct {
                fn handler(_: ?*anyopaque, _: ApiResponse) void {}
            }.handler,
            .on_error = struct {
                fn handler(ctx: ?*anyopaque, err: ApiError) void {
                    const c: *TestCtx = @ptrCast(@alignCast(ctx));
                    c.error_received.* = true;
                    c.error_message.* = err.info.message();
                }
            }.handler,
            .ctx = &test_ctx,
        },
    );

    try std.testing.expect(error_received);
    try std.testing.expect(std.mem.indexOf(u8, error_message, "exceeds maximum") != null);
}

test "a custom Content-Type replaces the JSON default" {
    const Header = http_client.HttpClient.Header;
    const Ignore = struct {
        fn success(_: ?*anyopaque, _: ApiResponse) void {}
        fn chunk(_: ?*anyopaque, _: []const u8) void {}
        fn complete(_: ?*anyopaque) void {}
        fn failure(_: ?*anyopaque, _: ApiError) void {}
    };
    var mock = mock_client_mod.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();

    const custom = [_]Header{
        .{ .name = "content-type", .value = "application/vnd.test+json" },
        .{ .name = "X-Tag", .value = "a" },
        .{ .name = "X-Tag", .value = "b" },
    };
    const cases = [_]struct { headers: ?[]const Header, count: usize, content_type: []const u8 }{
        .{ .headers = null, .count = 1, .content_type = "application/json" },
        .{ .headers = custom[1..], .count = 3, .content_type = "application/json" },
        .{ .headers = &custom, .count = 3, .content_type = "application/vnd.test+json" },
    };
    for (cases) |case| {
        const options: PostJsonToApiOptions = .{ .url = "https://fixture.invalid", .headers = case.headers, .body = .{ .string = "x" } };
        for ([_]bool{ false, true }) |stream| {
            if (stream) {
                postJsonToApiStreaming(mock.asInterface(), options, std.testing.allocator, .{ .on_chunk = Ignore.chunk, .on_complete = Ignore.complete, .on_error = Ignore.failure });
            } else {
                postJsonToApi(mock.asInterface(), options, std.testing.allocator, .{ .on_success = Ignore.success, .on_error = Ignore.failure });
            }
            const sent = mock.lastRequest().?;
            try std.testing.expectEqual(case.count, sent.headers.len);
            try std.testing.expectEqualStrings(case.content_type, sent.header("Content-Type").?);
        }
    }
}

test "streaming API enforces a cumulative size limit even when the transport ignores it" {
    const Capture = struct {
        bytes: usize = 0,
        completed: usize = 0,
        errors: usize = 0,

        fn chunk(ctx: ?*anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.bytes += data.len;
        }
        fn complete(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.completed += 1;
        }
        fn fail(ctx: ?*anyopaque, err: ApiError) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(std.mem.indexOf(u8, err.info.message(), "exceeds maximum") != null);
            self.errors += 1;
        }
    };
    var mock = mock_client_mod.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setStreamingChunks(&.{ "abc", "def", "g" });
    for ([_]usize{ 3, 7 }) |limit| {
        var capture: Capture = .{};
        postJsonToApiStreaming(mock.asInterface(), .{
            .url = "https://fixture.invalid",
            .body = .{ .string = "x" },
            .max_response_size = limit,
        }, std.testing.allocator, .{
            .ctx = &capture,
            .on_chunk = Capture.chunk,
            .on_complete = Capture.complete,
            .on_error = Capture.fail,
        });
        try std.testing.expectEqual(limit, capture.bytes);
        try std.testing.expectEqual(@as(usize, @intFromBool(limit == 7)), capture.completed);
        try std.testing.expectEqual(@as(usize, @intFromBool(limit == 3)), capture.errors);
    }
}

test "POST abort and zero timeout reject before dispatch for both response modes" {
    const Capture = struct {
        canceled: usize = 0,
        timed_out: usize = 0,
        fn success(_: ?*anyopaque, _: ApiResponse) void {}
        fn chunk(_: ?*anyopaque, _: []const u8) void {}
        fn complete(_: ?*anyopaque) void {}
        fn fail(ctx: ?*anyopaque, err: ApiError) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, err.info.message(), "Canceled")) self.canceled += 1;
            if (std.mem.eql(u8, err.info.message(), "Timeout")) self.timed_out += 1;
        }
    };
    const allocator = std.testing.allocator;
    var mock = mock_client_mod.MockHttpClient.init(allocator);
    defer mock.deinit();
    var capture: Capture = .{};
    const callbacks: ApiCallbacks = .{ .ctx = &capture, .on_success = Capture.success, .on_error = Capture.fail };
    var signal: std.Io.Event = .unset;
    signal.set(std.testing.io);
    for ([_]bool{ true, false }) |abort| {
        const options: PostJsonToApiOptions = .{
            .url = "fixture",
            .body = .{ .string = "x" },
            .abort_signal = if (abort) &signal else null,
            .timeout_ms = if (abort) null else 0,
        };
        postToApi(mock.asInterface(), .{
            .url = options.url,
            .body = "x",
            .abort_signal = options.abort_signal,
            .timeout_ms = options.timeout_ms,
        }, allocator, callbacks);
        postJsonToApi(mock.asInterface(), options, allocator, callbacks);
        postJsonToApiStreaming(mock.asInterface(), options, allocator, .{
            .ctx = &capture,
            .on_chunk = Capture.chunk,
            .on_complete = Capture.complete,
            .on_error = Capture.fail,
        });
    }
    try std.testing.expectEqual(0, mock.requestCount());
    try std.testing.expectEqual(3, capture.canceled);
    try std.testing.expectEqual(3, capture.timed_out);
}
