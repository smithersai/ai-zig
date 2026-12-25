const std = @import("std");
const ErrorDiagnostic = @import("provider").ErrorDiagnostic;
const http = @import("http/client.zig");

/// A transport can release its buffers as soon as its callback returns.
/// Copy success bytes into the request arena and populate diagnostics while
/// the error message or non-2xx body is still valid.
/// POST a request and return the body of a 2xx response, copied into `allocator`.
/// Failures are described in `diagnostic`.
pub fn postForBody(
    client: http.HttpClient,
    url: []const u8,
    headers: std.StringHashMap([]const u8),
    body: []const u8,
    allocator: std.mem.Allocator,
    provider: []const u8,
    diagnostic: ?*ErrorDiagnostic,
) ![]const u8 {
    var capture = ResponseCapture{ .allocator = allocator, .provider = provider, .diagnostic = diagnostic };
    try client.post(url, headers, body, allocator, ResponseCapture.onResponse, ResponseCapture.onError, &capture);
    return capture.result;
}

const ResponseCapture = struct {
    allocator: std.mem.Allocator,
    provider: []const u8,
    diagnostic: ?*ErrorDiagnostic,
    result: error{ ApiCallError, NoResponse, OutOfMemory }![]const u8 = error.NoResponse,

    fn onResponse(ctx: ?*anyopaque, response: http.HttpClient.Response) void {
        const self: *ResponseCapture = @ptrCast(@alignCast(ctx.?));
        if (!response.isSuccess()) {
            if (self.diagnostic) |diag| {
                diag.provider = self.provider;
                diag.populateFromResponse(response.status_code, response.body);
            }
            self.result = error.ApiCallError;
            return;
        }
        self.result = self.allocator.dupe(u8, response.body);
    }

    fn onError(ctx: ?*anyopaque, err: http.HttpClient.HttpError) void {
        const self: *ResponseCapture = @ptrCast(@alignCast(ctx.?));
        if (self.diagnostic) |diag| {
            diag.provider = self.provider;
            diag.kind = .network;
            diag.setMessage(err.message);
            if (err.status_code) |code| {
                diag.status_code = code;
                diag.classifyStatus();
            }
        }
        self.result = error.ApiCallError;
    }
};

test "capture propagates out of memory without retaining a borrowed body" {
    var capture = ResponseCapture{ .allocator = std.testing.failing_allocator, .provider = "test", .diagnostic = null };
    try std.testing.expectError(error.NoResponse, capture.result);
    ResponseCapture.onResponse(&capture, .{ .status_code = 200, .headers = &.{}, .body = "ok" });
    try std.testing.expectError(error.OutOfMemory, capture.result);
}
