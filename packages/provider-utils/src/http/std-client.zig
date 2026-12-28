const std = @import("std");
const client_mod = @import("client.zig");

/// HTTP client implementation using Zig 0.17's standard library `std.http.Client`.
///
/// Supports both one-shot (non-streaming) and streaming requests over HTTP/HTTPS
/// with automatic TLS certificate handling.
pub const StdHttpClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    const Self = @This();

    /// Initialize a new HTTP client
    pub fn init(allocator: std.mem.Allocator) Self {
        return initWithIo(allocator, std.Io.Threaded.global_single_threaded.io());
    }

    /// Provide the caller\x27s I/O implementation for HTTP requests.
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
        .cancel = null,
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

    fn send(self: *Self, req: client_mod.HttpClient.Request, allocator: std.mem.Allocator, delivery: Delivery) !void {
        var http_client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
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
        try deliverBody(reader, allocator, req.max_response_size, status, headers, delivery);
    }

    fn deliverBody(
        body: *std.Io.Reader,
        allocator: std.mem.Allocator,
        max_size: ?usize,
        status: u16,
        headers: []const client_mod.HttpClient.Header,
        delivery: Delivery,
    ) !void {
        if (delivery == .buffered) {
            const bytes = try body.allocRemaining(allocator, if (max_size) |limit| .limited(limit) else .unlimited);
            defer allocator.free(bytes);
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
            if (n > remaining) return error.StreamTooLong;
            remaining -= n;
            if (n != 0) callbacks.on_chunk(callbacks.ctx, read_buf[0..n]);
        }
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
            error.ConnectionRefused,
            error.Timeout,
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
    } });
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
    try StdHttpClient.deliverBody(&reader, std.testing.allocator, 3, 200, headers, delivery);
    try std.testing.expect(capture.matched);
    var oversized = std.Io.Reader.fixed("abcdef");
    try std.testing.expectError(error.StreamTooLong, StdHttpClient.deliverBody(&oversized, std.testing.allocator, 3, 200, headers, delivery));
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
        const result = StdHttpClient.deliverBody(&reader, std.testing.allocator, limit, 200, &.{}, delivery);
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
