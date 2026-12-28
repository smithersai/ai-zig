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
        .allocator = allocator,
        .request = request,
        .parser = EventSourceParser.init(allocator),
        .on_event = on_event,
        .ctx = ctx,
    };
    defer state.parser.deinit();
    defer state.error_body.deinit(allocator);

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
            diagnostic.populateFromResponse(state.status, state.error_body.items);
        }
        return error.ApiCallError;
    }
}

const State = struct {
    allocator: std.mem.Allocator,
    request: EventStreamRequest,
    parser: EventSourceParser,
    on_event: *const fn (ctx: ?*anyopaque, event: EventSourceParser.Event) void,
    ctx: ?*anyopaque,
    status: u16 = 200,
    error_body: std.ArrayList(u8) = .empty,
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
        } else {
            self.error_body.appendSlice(self.allocator, chunk) catch |err| {
                self.failure = err;
            };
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
