const std = @import("std");
const client_mod = @import("client.zig");

/// HTTP client implementation using Zig 0.17's standard library `std.http.Client`.
///
/// Supports both one-shot (non-streaming) and streaming requests over HTTP/HTTPS
/// with automatic TLS certificate handling. Requests with a timeout or abort
/// event run on a concurrent I/O task, including successful callbacks. The call
/// waits for the task to exit before returning. Other requests stay inline and
/// observe client-wide cancellation at I/O and callback boundaries.
pub const StdHttpClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cancel_epoch: std.atomic.Value(u32) = .init(0),

    const Self = @This();

    /// Initialize a new HTTP client
    pub fn init(allocator: std.mem.Allocator) Self {
        return initWithIo(allocator, std.Io.Threaded.global_single_threaded.io());
    }

    /// Provide the caller's I/O implementation for HTTP requests.
    pub fn initWithIo(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{ .allocator = allocator, .io = io };
    }

    /// Deinitialize the HTTP client
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Get the HttpClient interface for this implementation
    pub fn asInterface(self: *Self) client_mod.HttpClient {
        return .{
            .vtable = &vtable,
            .impl = self,
        };
    }

    const vtable = client_mod.HttpClient.VTable{
        .request = doRequest,
        .requestStreaming = doRequestStreaming,
        .cancel = cancel,
    };

    /// Map our Method enum to std.http.Method
    fn mapMethod(method: client_mod.HttpClient.Method) std.http.Method {
        return switch (method) {
            .GET => .GET,
            .POST => .POST,
            .PUT => .PUT,
            .DELETE => .DELETE,
            .PATCH => .PATCH,
            .HEAD => .HEAD,
            .OPTIONS => .OPTIONS,
        };
    }

    /// Build extra_headers array from our Header slice.
    /// Returns a slice of std.http.Header pointing into the original data.
    fn buildExtraHeaders(
        headers: []const client_mod.HttpClient.Header,
        buf: []std.http.Header,
    ) []const std.http.Header {
        var count: usize = 0;
        for (headers) |h| {
            // Skip standard headers that std.http.Client handles via .headers
            if (std.ascii.eqlIgnoreCase(h.name, "host")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) continue;
            if (count >= buf.len) break;
            buf[count] = .{ .name = h.name, .value = h.value };
            count += 1;
        }
        return buf[0..count];
    }

    /// Extract content-type header override if present
    fn getContentType(headers: []const client_mod.HttpClient.Header) std.http.Client.Request.Headers.Value {
        for (headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                return .{ .override = h.value };
            }
        }
        return .default;
    }

    /// Extract authorization header override if present
    fn getAuthorization(headers: []const client_mod.HttpClient.Header) std.http.Client.Request.Headers.Value {
        for (headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                return .{ .override = h.value };
            }
        }
        return .default;
    }

    /// Get the User-Agent header value from request headers, if set
    fn getUserAgent(headers: []const client_mod.HttpClient.Header) std.http.Client.Request.Headers.Value {
        for (headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                return .{ .override = h.value };
            }
        }
        return .default;
    }

    /// Collect response headers from the raw head bytes into caller-allocated buffer
    fn collectHeaders(
        head: std.http.Client.Response.Head,
        header_buf: []client_mod.HttpClient.Header,
    ) []const client_mod.HttpClient.Header {
        var count: usize = 0;
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (count >= header_buf.len) break;
            header_buf[count] = .{ .name = h.name, .value = h.value };
            count += 1;
        }
        return header_buf[0..count];
    }

    fn doRequest(
        impl: *anyopaque,
        req: client_mod.HttpClient.Request,
        allocator: std.mem.Allocator,
        on_response: *const fn (ctx: ?*anyopaque, response: client_mod.HttpClient.Response) void,
        on_error: *const fn (ctx: ?*anyopaque, err: client_mod.HttpClient.HttpError) void,
        ctx: ?*anyopaque,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));

        self.send(req, allocator, .{ .buffered = .{ .ctx = ctx, .on_response = on_response } }) catch |err| {
            on_error(ctx, requestError(err));
        };
    }

    fn doRequestStreaming(
        impl: *anyopaque,
        req: client_mod.HttpClient.Request,
        allocator: std.mem.Allocator,
        callbacks: client_mod.HttpClient.StreamCallbacks,
    ) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        self.send(req, allocator, .{ .streaming = callbacks }) catch |err| {
            callbacks.on_error(callbacks.ctx, requestError(err));
        };
    }

    const Delivery = union(enum) {
        buffered: struct {
            ctx: ?*anyopaque,
            on_response: *const fn (?*anyopaque, client_mod.HttpClient.Response) void,
        },
        streaming: client_mod.HttpClient.StreamCallbacks,
    };

    /// Cancel active requests without leaving the client canceled for later calls.
    fn cancel(impl: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(impl));
        _ = self.cancel_epoch.fetchAdd(1, .release);
    }

    // Concurrent Threaded instances install and restore process signal handlers.
    // Share the fallback until the last overlapping request finishes so an
    // earlier request cannot restore handlers while a later one still uses them.
    const Fallback = struct {
        var mutex: std.Io.Mutex = .init;
        var active: usize = 0;
        var backend: std.Io.Threaded = undefined;

        fn acquire() std.Io {
            const io = std.Io.Threaded.global_single_threaded.io();
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            if (active == 0) backend = .init(std.heap.page_allocator, .{});
            active += 1;
            return backend.io();
        }

        fn release() void {
            const io = std.Io.Threaded.global_single_threaded.io();
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            active -= 1;
            if (active == 0) backend.deinit();
        }
    };

    const Control = struct {
        client: *Self,
        io: std.Io,
        epoch: u32,
        signal: ?*std.Io.Event,
        deadline_ns: ?i96,
        done: std.Io.Event = .unset,

        fn init(client: *Self, req: client_mod.HttpClient.Request) Control {
            return .{
                .client = client,
                .io = client.io,
                .epoch = client.cancel_epoch.load(.acquire),
                .signal = req.abort_signal,
                .deadline_ns = if (req.timeout_ms) |ms|
                    std.Io.Clock.awake.now(client.io).toNanoseconds() + @as(i96, ms) * std.time.ns_per_ms
                else
                    null,
            };
        }

        fn check(self: *const Control) !void {
            if (self.client.cancel_epoch.load(.acquire) != self.epoch) return error.Canceled;
            if (self.signal) |event| {
                if (event.isSet()) return error.Canceled;
            }
            if (self.deadline_ns) |deadline| {
                if (std.Io.Clock.awake.now(self.io).toNanoseconds() >= deadline) return error.Timeout;
            }
        }

        fn run(self: *Control, comptime operation: anytype, args: anytype) !void {
            try self.check();
            // With no requested deadline or abort event, preserve inline execution.
            if (self.signal == null and self.deadline_ns == null) return @call(.auto, operation, .{self} ++ args);

            // The default single-threaded I/O backend cannot cancel blocked reads.
            // Retain a caller-provided backend, including its cancellation semantics.
            const fallback = self.io.userdata == std.Io.Threaded.global_single_threaded.io().userdata;
            if (fallback) self.io = Fallback.acquire();
            defer if (fallback) {
                self.io = self.client.io;
                Fallback.release();
            };

            const Task = struct {
                fn invoke(control: *Control, context: @TypeOf(args)) anyerror!void {
                    defer control.done.set(control.io);
                    try control.check();
                    return @call(.auto, operation, .{control} ++ context);
                }
            };
            var pending = try self.io.concurrent(Task.invoke, .{ self, args });
            while (true) {
                self.check() catch |reason| {
                    // Join before returning. If a terminal callback won the race,
                    // preserve its success instead of also calling on_error.
                    pending.cancel(self.io) catch return reason;
                    return;
                };
                var wait_ns: i96 = 10 * std.time.ns_per_ms;
                if (self.deadline_ns) |deadline| {
                    wait_ns = @min(wait_ns, deadline - std.Io.Clock.awake.now(self.io).toNanoseconds());
                    if (wait_ns <= 0) continue;
                }
                self.done.waitTimeout(self.io, .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromNanoseconds(wait_ns),
                } }) catch |err| switch (err) {
                    error.Timeout => continue,
                    error.Canceled => {
                        pending.cancel(self.io) catch return err;
                        return;
                    },
                };
                return pending.await(self.io);
            }
        }
    };

    fn send(self: *Self, req: client_mod.HttpClient.Request, allocator: std.mem.Allocator, delivery: Delivery) !void {
        var control = Control.init(self, req);
        try control.run(sendRequest, .{ req, allocator, delivery });
    }

    fn sendRequest(control: *Control, req: client_mod.HttpClient.Request, allocator: std.mem.Allocator, delivery: Delivery) !void {
        const self = control.client;
        var http_client: std.http.Client = .{ .allocator = self.allocator, .io = control.io };
        defer http_client.deinit();

        const uri = std.Uri.parse(req.url) catch return error.InvalidUri;
        var extra_header_buf: [client_mod.HttpClient.max_header_count]std.http.Header = undefined;
        var http_req = try http_client.request(mapMethod(req.method), uri, .{
            .extra_headers = buildExtraHeaders(req.headers, &extra_header_buf),
            .headers = .{
                .content_type = getContentType(req.headers),
                .authorization = getAuthorization(req.headers),
                .user_agent = getUserAgent(req.headers),
                // Compression can hold server-sent events back until a block fills.
                .accept_encoding = if (delivery == .streaming) .{ .override = "identity" } else .default,
            },
            // A request body cannot be replayed, so report its redirect instead.
            .redirect_behavior = if (req.body == null) @fromBackingInt(@intCast(3)) else .unhandled,
            .keep_alive = false,
        });
        defer http_req.deinit();
        try control.check();

        if (req.body) |body| {
            http_req.transfer_encoding = .{ .content_length = body.len };
            var bw = try http_req.sendBodyUnflushed(&.{});
            try bw.writer.writeAll(body);
            try bw.end();
            try http_req.connection.?.flush();
        } else {
            try http_req.sendBodiless();
        }

        var redirect_buf: [8 * 1024]u8 = undefined;
        var response = try http_req.receiveHead(&redirect_buf);
        try control.check();
        // Reading the body invalidates the head. Buffered callbacks need a copy
        // until both the headers and the decoded body can be delivered together.
        var head = response.head;
        if (delivery == .buffered) head.bytes = try allocator.dupe(u8, head.bytes);
        defer if (delivery == .buffered) allocator.free(head.bytes);
        var header_buf: [client_mod.HttpClient.max_header_count]client_mod.HttpClient.Header = undefined;
        const headers = collectHeaders(head, &header_buf);
        const status = @backingInt(head.status);
        if (delivery == .streaming) {
            const callbacks = delivery.streaming;
            if (callbacks.on_headers) |notify| notify(callbacks.ctx, status, headers);
            try control.check();
        }

        const decompress_len: usize = switch (head.content_encoding) {
            .identity => 0,
            .compress => return error.UnsupportedCompressionMethod,
            .zstd => std.compress.zstd.default_window_len,
            .deflate, .gzip => std.compress.flate.max_window_len,
        };
        const decompress_buf = try self.allocator.alloc(u8, decompress_len);
        defer self.allocator.free(decompress_buf);
        var transfer_buf: [8192]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        try deliverBody(reader, allocator, req.max_response_size, status, headers, delivery, control);
    }

    fn deliverBody(
        body: *std.Io.Reader,
        allocator: std.mem.Allocator,
        max_size: ?usize,
        status: u16,
        headers: []const client_mod.HttpClient.Header,
        delivery: Delivery,
        control: ?*const Control,
    ) !void {
        if (control) |c| try c.check();
        if (delivery == .buffered) {
            const bytes = try body.allocRemaining(allocator, if (max_size) |limit| .limited(limit) else .unlimited);
            defer allocator.free(bytes);
            if (control) |c| try c.check();
            delivery.buffered.on_response(delivery.buffered.ctx, .{
                .status_code = status,
                .headers = headers,
                .body = bytes,
            });
            return;
        }

        const callbacks = delivery.streaming;
        var remaining = max_size orelse std.math.maxInt(usize);
        var read_buf: [8192]u8 = undefined;
        while (true) {
            var target = std.Io.Writer.fixed(&read_buf);
            // At the limit, probe one byte to distinguish an exact fit from an overrun.
            const n = body.stream(&target, .limited(@max(1, @min(read_buf.len, remaining)))) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (control) |c| try c.check();
            if (n > remaining) return error.StreamTooLong;
            remaining -= n;
            if (n != 0) callbacks.on_chunk(callbacks.ctx, read_buf[0..n]);
            if (control) |c| try c.check();
        }
        if (control) |c| try c.check();
        callbacks.on_complete(callbacks.ctx);
    }

    fn requestError(err: anyerror) client_mod.HttpClient.HttpError {
        return .{
            .kind = mapFetchError(err),
            .message = if (err == error.StreamTooLong) "Response body exceeds maximum allowed size" else @errorName(err),
        };
    }

    /// Map fetch errors to our error kinds
    fn mapFetchError(err: anyerror) client_mod.HttpClient.HttpError.ErrorKind {
        return switch (err) {
            error.Timeout => .timeout,
            error.Canceled => .aborted,
            error.ConnectionRefused,
            error.NetworkUnreachable,
            error.ConnectionResetByPeer,
            => .connection_failed,

            error.TlsInitializationFailed,
            error.CertificateBundleLoadFailure,
            => .ssl_error,

            error.HttpRedirectLocationOversize,
            error.TooManyHttpRedirects,
            error.RedirectRequiresResend,
            => .too_many_redirects,

            error.StreamTooLong => .response_too_large,

            error.WriteFailed, error.ReadFailed => .connection_failed,

            error.InvalidUri, error.UnsupportedCompressionMethod => .invalid_response,

            else => .unknown,
        };
    }
};

/// Create a StdHttpClient instance
pub fn createStdHttpClient(allocator: std.mem.Allocator) StdHttpClient {
    return StdHttpClient.init(allocator);
}

test "StdHttpClient initialization" {
    const allocator = std.testing.allocator;

    var client = StdHttpClient.init(allocator);
    defer client.deinit();

    const interface = client.asInterface();
    _ = interface;
}

test "deliverBody delivers more buffered data than one read holds exactly once" {
    const Received = struct {
        len: usize = 0,
        sum: u64 = 0,
        completed: usize = 0,

        fn onChunk(ctx: ?*anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.len += chunk.len;
            if (self.len > 100_000) @panic("body delivered more than once");
            for (chunk) |c| self.sum += c;
        }
        fn onComplete(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.completed += 1;
        }
        fn onError(_: ?*anyopaque, _: client_mod.HttpClient.HttpError) void {
            @panic("unexpected error");
        }
    };

    var body: [20_000]u8 = undefined;
    var expected: u64 = 0;
    for (&body, 0..) |*c, i| {
        c.* = @truncate(i);
        expected += c.*;
    }
    var reader = std.Io.Reader.fixed(&body);
    var received: Received = .{};
    try StdHttpClient.deliverBody(&reader, std.testing.allocator, null, 200, &.{}, .{ .streaming = .{
        .on_chunk = Received.onChunk,
        .on_complete = Received.onComplete,
        .on_error = Received.onError,
        .ctx = &received,
    } }, null);
    try std.testing.expectEqual(body.len, received.len);
    try std.testing.expectEqual(expected, received.sum);
    try std.testing.expectEqual(1, received.completed);
}

test "buffered responses deliver headers and stop at the first byte over the limit" {
    const Http = client_mod.HttpClient;
    const Capture = struct {
        count: usize = 0,
        matched: bool = false,

        fn receive(ctx: ?*anyopaque, response: Http.Response) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            self.matched = response.status_code == 200 and
                std.mem.eql(u8, response.body, "abc") and
                std.mem.eql(u8, response.getHeader("content-type") orelse "", "text/plain") and
                std.mem.eql(u8, response.getHeader("X-REQUEST-ID") orelse "", "abc123") and
                std.mem.eql(u8, response.getHeader("Retry-After") orelse "", "30");
        }
    };

    const head = try std.http.Client.Response.Head.parse("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-Request-Id: abc123\r\nretry-after: 30\r\n\r\n");
    var header_buf: [Http.max_header_count]Http.Header = undefined;
    const headers = StdHttpClient.collectHeaders(head, &header_buf);
    var capture: Capture = .{};
    const delivery: StdHttpClient.Delivery = .{ .buffered = .{ .ctx = &capture, .on_response = Capture.receive } };
    var reader = std.Io.Reader.fixed("abc");
    try StdHttpClient.deliverBody(&reader, std.testing.allocator, 3, 200, headers, delivery, null);
    try std.testing.expect(capture.matched);
    var oversized = std.Io.Reader.fixed("abcdef");
    try std.testing.expectError(error.StreamTooLong, StdHttpClient.deliverBody(&oversized, std.testing.allocator, 3, 200, headers, delivery, null));
    try std.testing.expectEqual(4, oversized.seek);
    try std.testing.expectEqual(1, capture.count);
    try std.testing.expectEqual(.response_too_large, StdHttpClient.requestError(error.StreamTooLong).kind);
}

test "streaming response limits count decoded bytes across reads including zero and exact fits" {
    const Capture = struct {
        bytes: usize = 0,
        completed: usize = 0,

        fn chunk(ctx: ?*anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.bytes += bytes.len;
        }
        fn complete(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.completed += 1;
        }
        fn fail(_: ?*anyopaque, _: client_mod.HttpClient.HttpError) void {
            unreachable;
        }
    };
    const bytes: [18_000]u8 = @splat('x');
    for ([_]usize{ 0, 8192, 9000, bytes.len }) |limit| {
        var capture: Capture = .{};
        const delivery: StdHttpClient.Delivery = .{ .streaming = .{
            .ctx = &capture,
            .on_chunk = Capture.chunk,
            .on_complete = Capture.complete,
            .on_error = Capture.fail,
        } };
        var reader = std.Io.Reader.fixed(&bytes);
        const result = StdHttpClient.deliverBody(&reader, std.testing.allocator, limit, 200, &.{}, delivery, null);
        if (limit == bytes.len) {
            try result;
            try std.testing.expectEqual(1, capture.completed);
        } else {
            try std.testing.expectError(error.StreamTooLong, result);
            try std.testing.expectEqual(limit + 1, reader.seek);
            try std.testing.expectEqual(0, capture.completed);
        }
        try std.testing.expectEqual(limit, capture.bytes);
    }
}

test "request controls interrupt delayed I/O and join before returning" {
    const Fixture = struct {
        fn delayed(control: *StdHttpClient.Control, finished: *bool) !void {
            if (control.client.io.userdata == std.testing.io.userdata) {
                try std.testing.expect(control.io.userdata == std.testing.io.userdata);
            } else {
                const shared = StdHttpClient.Fallback.acquire();
                defer StdHttpClient.Fallback.release();
                try std.testing.expect(control.io.userdata == shared.userdata);
            }
            try std.Io.sleep(control.io, .fromSeconds(3), .awake);
            finished.* = true;
        }
        fn cancelSignal(control: *StdHttpClient.Control, finished: *bool) !void {
            control.signal.?.set(control.io);
            try delayed(control, finished);
        }
        fn cancelClient(control: *StdHttpClient.Control, finished: *bool) !void {
            control.client.asInterface().cancel();
            try delayed(control, finished);
        }
        fn terminal(control: *StdHttpClient.Control, finished: *bool) !void {
            finished.* = true;
            control.client.asInterface().cancel();
        }
    };
    var client = StdHttpClient.init(std.testing.allocator);
    defer client.deinit();
    var finished = false;
    var request: client_mod.HttpClient.Request = .{ .url = "fixture", .method = .GET, .headers = &.{}, .timeout_ms = 25 };
    const start = std.Io.Clock.awake.now(client.io).toNanoseconds();
    var deadline = StdHttpClient.Control.init(&client, request);
    try std.testing.expectError(error.Timeout, deadline.run(Fixture.delayed, .{&finished}));
    try std.testing.expectEqual(.timeout, StdHttpClient.requestError(error.Timeout).kind);

    var signal: std.Io.Event = .unset;
    request.timeout_ms = null;
    request.abort_signal = &signal;
    var custom = StdHttpClient.initWithIo(std.testing.allocator, std.testing.io);
    defer custom.deinit();
    var aborted = StdHttpClient.Control.init(&custom, request);
    try std.testing.expectError(error.Canceled, aborted.run(Fixture.cancelSignal, .{&finished}));
    try std.testing.expectEqual(.aborted, StdHttpClient.requestError(error.Canceled).kind);

    signal.reset();
    var canceled = StdHttpClient.Control.init(&client, request);
    try std.testing.expectError(error.Canceled, canceled.run(Fixture.cancelClient, .{&finished}));
    try std.testing.expect(!finished);
    try std.testing.expect(std.Io.Clock.awake.now(client.io).toNanoseconds() - start < 2 * std.time.ns_per_s);

    // A completed callback wins a simultaneous cancellation, and the next
    // request is not poisoned by cancellation of the previous one.
    var terminal = StdHttpClient.Control.init(&client, request);
    try terminal.run(Fixture.terminal, .{&finished});
    try std.testing.expect(finished);
}

test "stream cancellation inside the first chunk suppresses later callbacks" {
    const Capture = struct {
        client: client_mod.HttpClient,
        chunks: usize = 0,
        completed: bool = false,
        fn chunk(ctx: ?*anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.chunks += 1;
            self.client.cancel();
        }
        fn complete(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.completed = true;
        }
        fn fail(_: ?*anyopaque, _: client_mod.HttpClient.HttpError) void {
            unreachable;
        }
    };
    var client = StdHttpClient.init(std.testing.allocator);
    defer client.deinit();
    const control = StdHttpClient.Control.init(&client, .{ .url = "fixture", .method = .GET, .headers = &.{} });
    var capture: Capture = .{ .client = client.asInterface() };
    const bytes: [9000]u8 = @splat('x');
    var body = std.Io.Reader.fixed(&bytes);
    const delivery: StdHttpClient.Delivery = .{ .streaming = .{
        .ctx = &capture,
        .on_chunk = Capture.chunk,
        .on_complete = Capture.complete,
        .on_error = Capture.fail,
    } };
    try std.testing.expectError(error.Canceled, StdHttpClient.deliverBody(&body, std.testing.allocator, null, 200, &.{}, delivery, &control));
    try std.testing.expectEqual(1, capture.chunks);
    try std.testing.expect(!capture.completed);
    try std.testing.expectEqual(8192, body.seek);
}
