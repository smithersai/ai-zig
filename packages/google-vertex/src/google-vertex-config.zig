const std = @import("std");
const provider_utils = @import("provider-utils");
const HttpClient = provider_utils.HttpClient;

/// Configuration for Google Vertex AI API
pub const GoogleVertexConfig = struct {
    /// Provider name
    provider: []const u8 = "google.vertex.chat",

    /// Base URL for API calls
    base_url: []const u8,

    /// Function to get headers.
    /// Caller owns the returned HashMap and must call deinit() when done.
    headers_fn: ?*const fn (*const GoogleVertexConfig, std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) = null,

    /// API key for express mode
    api_key: ?[]const u8 = null,

    /// Extra headers from the provider settings, borrowed from the caller
    headers: ?std.StringHashMap([]const u8) = null,

    /// Custom HTTP client
    http_client: ?HttpClient = null,

    /// ID generator function
    generate_id: ?*const fn () []const u8 = null,

    /// Headers for one request. `call_headers` replace the ones from `headers_fn`.
    /// Names and values are borrowed; the caller owns the returned map.
    pub fn requestHeaders(
        self: *const GoogleVertexConfig,
        allocator: std.mem.Allocator,
        call_headers: ?std.StringHashMap([]const u8),
    ) error{OutOfMemory}!std.StringHashMap([]const u8) {
        var headers = std.StringHashMap([]const u8).init(allocator);
        errdefer headers.deinit();
        try headers.put("Content-Type", "application/json");
        if (self.headers_fn) |headers_fn| {
            var configured = try headers_fn(self, allocator);
            defer configured.deinit();
            try mergeHeaders(&headers, configured);
        }
        if (call_headers) |extra| try mergeHeaders(&headers, extra);
        return headers;
    }

    /// Return prediction bytes owned by the request arena. A transport may reuse
    /// its response buffer immediately after the callback returns.
    pub fn postPrediction(
        self: *const GoogleVertexConfig,
        arena: std.mem.Allocator,
        url: []const u8,
        headers: std.StringHashMap([]const u8),
        body: []const u8,
    ) ![]const u8 {
        const client = self.http_client orelse return error.NoHttpClient;
        const list = try arena.alloc(provider_utils.HttpHeader, headers.count());
        var iter = headers.iterator();
        for (list) |*header| {
            const entry = iter.next().?;
            header.* = .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* };
        }

        const Capture = struct {
            allocator: std.mem.Allocator,
            result: error{ NoResponse, HttpRequestFailed, OutOfMemory }![]const u8 = error.NoResponse,

            fn onResponse(ctx: ?*anyopaque, response: provider_utils.HttpResponse) void {
                const capture: *@This() = @ptrCast(@alignCast(ctx.?));
                capture.result = if (response.isSuccess())
                    capture.allocator.dupe(u8, response.body)
                else
                    error.HttpRequestFailed;
            }

            fn onError(ctx: ?*anyopaque, _: provider_utils.HttpError) void {
                const capture: *@This() = @ptrCast(@alignCast(ctx.?));
                capture.result = error.HttpRequestFailed;
            }
        };
        var capture = Capture{ .allocator = arena };
        client.request(.{
            .method = .POST,
            .url = url,
            .headers = list,
            .body = body,
        }, arena, Capture.onResponse, Capture.onError, &capture);
        return capture.result;
    }
};

/// Copy `extra` into `headers`, replacing any header whose name differs only by case
pub fn mergeHeaders(
    headers: *std.StringHashMap([]const u8),
    extra: std.StringHashMap([]const u8),
) error{OutOfMemory}!void {
    var extra_iter = extra.iterator();
    while (extra_iter.next()) |entry| {
        var names = headers.keyIterator();
        while (names.next()) |name| {
            if (std.ascii.eqlIgnoreCase(name.*, entry.key_ptr.*)) {
                headers.removeByPtr(name);
                break;
            }
        }
        try headers.put(entry.key_ptr.*, entry.value_ptr.*);
    }
}

/// Express mode base URL (for API key authentication)
pub const express_mode_base_url = "https://aiplatform.googleapis.com/v1/publishers/google";

/// Build the base URL for Google Vertex AI
pub fn buildBaseUrl(
    allocator: std.mem.Allocator,
    project: []const u8,
    location: []const u8,
    api_key: ?[]const u8,
) ![]const u8 {
    if (api_key != null) {
        return express_mode_base_url;
    }

    // For global region, use aiplatform.googleapis.com directly
    // For other regions, use region-aiplatform.googleapis.com
    if (std.mem.eql(u8, location, "global")) {
        return try std.fmt.allocPrint(
            allocator,
            "https://aiplatform.googleapis.com/v1beta1/projects/{s}/locations/{s}/publishers/google",
            .{ project, location },
        );
    }

    return try std.fmt.allocPrint(
        allocator,
        "https://{s}-aiplatform.googleapis.com/v1beta1/projects/{s}/locations/{s}/publishers/google",
        .{ location, project, location },
    );
}

test "buildBaseUrl with global location" {
    const allocator = std.testing.allocator;

    const url = try buildBaseUrl(allocator, "my-project", "global", null);
    defer allocator.free(url);

    try std.testing.expect(std.mem.indexOf(u8, url, "aiplatform.googleapis.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "my-project") != null);
}

test "buildBaseUrl with regional location" {
    const allocator = std.testing.allocator;

    const url = try buildBaseUrl(allocator, "my-project", "us-central1", null);
    defer allocator.free(url);

    try std.testing.expect(std.mem.indexOf(u8, url, "us-central1-aiplatform.googleapis.com") != null);
}

test "buildBaseUrl with API key" {
    const allocator = std.testing.allocator;

    const url = try buildBaseUrl(allocator, "my-project", "us-central1", "my-api-key");

    try std.testing.expectEqualStrings(express_mode_base_url, url);
}
