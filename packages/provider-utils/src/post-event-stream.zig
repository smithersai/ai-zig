const std = @import("std");
const ErrorDiagnostic = @import("provider").ErrorDiagnostic;
const HttpClient = @import("http/client.zig").HttpClient;
const EventSourceParser = @import("parse-json-event-stream.zig").EventSourceParser;

pub const EventStreamRequest = struct {
    url: []const u8,
    headers: std.StringHashMap([]const u8),
    body: []const u8,
    /// Provider name for the diagnostic
    provider: []const u8,
    /// Reset on entry. Non-2xx responses retain only the first response_body_capacity bytes.
    /// The excerpt and extracted message can contain sensitive provider data.
    diagnostic: ?*ErrorDiagnostic = null,
};

/// POST a request and pass the server-sent events of a 2xx response to `on_event`.
/// Events are only valid during the callback. Returns when the response has ended.
pub fn postEventStream(
    client: HttpClient,
    allocator: std.mem.Allocator,
    request: EventStreamRequest,
    on_event: *const fn (ctx: ?*anyopaque, event: EventSourceParser.Event) void,
    ctx: ?*anyopaque,
) !void {
    if (request.diagnostic) |diagnostic| diagnostic.* = .{};
    var headers = std.ArrayList(HttpClient.Header).empty;
    defer headers.deinit(allocator);
    var iter = request.headers.iterator();
    while (iter.next()) |entry| {
        try headers.append(allocator, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
    }

    var state = State{
        .request = request,
        .parser = EventSourceParser.init(allocator),
        .on_event = on_event,
        .ctx = ctx,
    };
    defer state.parser.deinit();

    client.requestStreaming(.{
        .method = .POST,
        .url = request.url,
        .headers = headers.items,
        .body = request.body,
    }, allocator, .{
        .on_headers = State.onHeaders,
        .on_chunk = State.onChunk,
        .on_complete = State.onComplete,
        .on_error = State.onError,
        .ctx = &state,
    });

    if (state.failure) |err| return err;
    if (!state.completed) return error.NoResponse;
    if (!state.isSuccess()) {
        if (request.diagnostic) |diagnostic| {
            diagnostic.provider = request.provider;
            diagnostic.populateFromResponse(state.status, state.error_body[0..state.error_body_len]);
        }
        return error.ApiCallError;
    }
}

const State = struct {
    request: EventStreamRequest,
    parser: EventSourceParser,
    on_event: *const fn (ctx: ?*anyopaque, event: EventSourceParser.Event) void,
    ctx: ?*anyopaque,
    status: u16 = 200,
    error_body: [ErrorDiagnostic.response_body_capacity]u8 = undefined,
    error_body_len: usize = 0,
    completed: bool = false,
    failure: ?anyerror = null,

    fn from(ctx: ?*anyopaque) *State {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn isSuccess(self: *const State) bool {
        return self.status >= 200 and self.status < 300;
    }

    fn onHeaders(ctx: ?*anyopaque, status: u16, _: []const HttpClient.Header) void {
        from(ctx).status = status;
    }

    fn onChunk(ctx: ?*anyopaque, chunk: []const u8) void {
        const self = from(ctx);
        if (self.failure != null) return;
        if (self.isSuccess()) {
            self.parser.feed(chunk, self.on_event, self.ctx) catch |err| {
                self.failure = err;
            };
        } else if (self.request.diagnostic != null) {
            // Drain the response without allocating or retaining bytes beyond the excerpt.
            const remaining = self.error_body[self.error_body_len..];
            const n = @min(remaining.len, chunk.len);
            @memcpy(remaining[0..n], chunk[0..n]);
            self.error_body_len += n;
        }
    }

    fn onComplete(ctx: ?*anyopaque) void {
        from(ctx).completed = true;
    }

    fn onError(ctx: ?*anyopaque, err: HttpClient.HttpError) void {
        const self = from(ctx);
        if (self.request.diagnostic) |diagnostic| {
            err.writeDiagnostic(diagnostic, self.request.provider);
        }
        self.failure = error.ApiCallError;
    }
};

test "transport diagnostics preserve timeouts and drop stale retry status on cancellation and success" {
    const Mock = @import("http/mock-client.zig").MockHttpClient;
    const Ignore = struct {
        fn event(_: ?*anyopaque, _: EventSourceParser.Event) void {}
    };
    const allocator = std.testing.allocator;
    var mock = Mock.init(allocator);
    defer mock.deinit();
    var diagnostic = ErrorDiagnostic{};
    const request: EventStreamRequest = .{
        .provider = "fixture",
        .url = "fixture",
        .body = "{}",
        .headers = std.StringHashMap([]const u8).init(allocator),
        .diagnostic = &diagnostic,
    };
    mock.setResponse(.{ .status_code = 429, .body = "retry" });
    try std.testing.expectError(error.ApiCallError, postEventStream(mock.asInterface(), allocator, request, Ignore.event, null));
    try std.testing.expect(diagnostic.is_retryable);
    try std.testing.expectEqualStrings("retry", diagnostic.responseBody().?);

    mock.setError(.{ .kind = .timeout, .message = "timed out" });
    try std.testing.expectError(error.ApiCallError, postEventStream(mock.asInterface(), allocator, request, Ignore.event, null));
    try std.testing.expectEqual(.timeout, diagnostic.kind);
    try std.testing.expect(diagnostic.is_retryable);
    try std.testing.expect(diagnostic.status_code == null);
    try std.testing.expect(diagnostic.responseBody() == null);

    mock.setError(.{ .kind = .aborted, .message = "stopped", .status_code = 503 });
    try std.testing.expectError(error.ApiCallError, postEventStream(mock.asInterface(), allocator, request, Ignore.event, null));
    try std.testing.expect(!diagnostic.is_retryable);
    try std.testing.expect(diagnostic.status_code == null);

    mock.setResponse(.{ .body = "" });
    try postEventStream(mock.asInterface(), allocator, request, Ignore.event, null);
    try std.testing.expectEqual(.none, diagnostic.kind);
    try std.testing.expect(diagnostic.message() == null);
}

fn unexpectedEvent(_: ?*anyopaque, _: EventSourceParser.Event) void {
    @panic("unexpected event from an error or empty stream");
}

test "postEventStream captures split JSON and clears the diagnostic before setup failure" {
    const Mock = @import("http/mock-client.zig").MockHttpClient;
    const testing = std.testing;
    var client = Mock.init(testing.allocator);
    defer client.deinit();
    var diagnostic: ErrorDiagnostic = .{};
    var request: EventStreamRequest = .{
        .url = "https://example.invalid",
        .headers = std.StringHashMap([]const u8).init(testing.allocator),
        .body = "",
        .provider = "first",
        .diagnostic = &diagnostic,
    };
    defer request.headers.deinit();

    client.setResponse(.{ .status_code = 429 });
    client.setStreamingChunks(&.{ "{\"error\":", "{\"message\":\"slow down\"}}" });
    try testing.expectError(error.ApiCallError, postEventStream(client.asInterface(), testing.allocator, request, unexpectedEvent, null));
    try testing.expectEqual(.rate_limit, diagnostic.kind);
    try testing.expect(diagnostic.is_retryable);
    try testing.expectEqualStrings("slow down", diagnostic.message().?);
    try testing.expectEqualStrings("{\"error\":{\"message\":\"slow down\"}}", diagnostic.responseBody().?);

    try request.headers.put("Accept", "text/event-stream");
    try testing.expectError(error.OutOfMemory, postEventStream(client.asInterface(), testing.failing_allocator, request, unexpectedEvent, null));
    try testing.expectEqual(1, client.requestCount());
    try testing.expectEqual(.none, diagnostic.kind);
    try testing.expect(diagnostic.responseBody() == null);
    try testing.expect(diagnostic.status_code == null);
    try testing.expect(!diagnostic.is_retryable);
}

test "postEventStream bounds non-2xx capture across chunks and discards unrequested bodies" {
    const Mock = @import("http/mock-client.zig").MockHttpClient;
    const testing = std.testing;
    var client = Mock.init(testing.allocator);
    defer client.deinit();
    var diagnostic: ErrorDiagnostic = .{};
    var request: EventStreamRequest = .{
        .url = "https://example.invalid",
        .headers = std.StringHashMap([]const u8).init(testing.allocator),
        .body = "",
        .provider = "test",
        .diagnostic = &diagnostic,
    };
    defer request.headers.deinit();

    const overflow = &@as([ErrorDiagnostic.response_body_capacity + 1]u8, @splat('x'));
    client.setResponse(.{ .status_code = 503 });
    client.setStreamingChunks(&.{ "prefix", overflow, "ignored" });
    // A header-free error stream must still report the HTTP failure with no request heap.
    try testing.expectError(error.ApiCallError, postEventStream(client.asInterface(), testing.failing_allocator, request, unexpectedEvent, null));
    try testing.expectEqual(.server_error, diagnostic.kind);
    try testing.expectEqual(503, diagnostic.status_code.?);
    try testing.expect(diagnostic.is_retryable);
    try testing.expectEqualStrings("Service Unavailable", diagnostic.message().?);
    const body = diagnostic.responseBody().?;
    try testing.expectEqual(ErrorDiagnostic.response_body_capacity, body.len);
    try testing.expectEqualStrings("prefix", body[0..6]);
    try testing.expectEqualStrings(overflow[0 .. body.len - 6], body[6..]);

    request.diagnostic = null;
    try testing.expectError(error.ApiCallError, postEventStream(client.asInterface(), testing.failing_allocator, request, unexpectedEvent, null));
}
