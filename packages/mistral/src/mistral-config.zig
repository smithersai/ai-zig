const std = @import("std");
const ErrorDiagnostic = @import("provider").ErrorDiagnostic;
const provider_utils = @import("provider-utils");
const HttpClient = provider_utils.HttpClient;

/// Mistral API configuration
pub const MistralConfig = struct {
    /// Provider name
    provider: []const u8 = "mistral",

    /// Base URL for API calls
    base_url: []const u8 = "https://api.mistral.ai/v1",

    /// Function to get headers.
    /// Caller owns the returned HashMap and must call deinit() when done.
    headers_fn: ?*const fn (*const MistralConfig, std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) = null,

    /// API key, used instead of the environment
    api_key: ?[]const u8 = null,

    /// Extra headers, which replace the ones from `headers_fn`
    headers: ?std.StringHashMap([]const u8) = null,

    /// HTTP client (optional)
    http_client: ?HttpClient = null,

    /// ID generator function
    generate_id: ?*const fn () []const u8 = null,

    /// Headers for one request: the configured ones, then `extra`, which take precedence
    pub fn requestHeaders(self: *const @This(), allocator: std.mem.Allocator, extra: ?std.StringHashMap([]const u8)) error{OutOfMemory}!std.StringHashMap([]const u8) {
        var headers = std.StringHashMap([]const u8).init(allocator);
        errdefer headers.deinit();
        try headers.put("Content-Type", "application/json");
        if (self.headers_fn) |headers_fn| {
            var configured = try headers_fn(self, allocator);
            defer configured.deinit();
            try provider_utils.mergeHeaders(&headers, configured);
        }
        if (extra) |call_headers| try provider_utils.mergeHeaders(&headers, call_headers);
        return headers;
    }

    /// POST a JSON body and return the body of a 2xx response. Everything is allocated from `arena`.
    pub fn postJson(
        self: *const @This(),
        arena: std.mem.Allocator,
        url: []const u8,
        body: std.json.Value,
        extra_headers: ?std.StringHashMap([]const u8),
        diagnostic: ?*ErrorDiagnostic,
    ) ![]const u8 {
        const client = self.http_client orelse return error.NoHttpClient;
        const headers = try self.requestHeaders(arena, extra_headers);
        const json = try std.json.Stringify.valueAlloc(arena, body, .{});
        return provider_utils.postForBody(client, url, headers, json, arena, self.provider, diagnostic);
    }
};

/// Build the chat completions URL
pub fn buildChatCompletionsUrl(
    allocator: std.mem.Allocator,
    base_url: []const u8,
) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/chat/completions", .{base_url});
}

/// Build the embeddings URL
pub fn buildEmbeddingsUrl(
    allocator: std.mem.Allocator,
    base_url: []const u8,
) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/embeddings", .{base_url});
}

test "buildChatCompletionsUrl" {
    const allocator = std.testing.allocator;
    const url = try buildChatCompletionsUrl(allocator, "https://api.mistral.ai/v1");
    defer allocator.free(url);
    try std.testing.expectEqualStrings("https://api.mistral.ai/v1/chat/completions", url);
}

test "buildEmbeddingsUrl" {
    const allocator = std.testing.allocator;
    const url = try buildEmbeddingsUrl(allocator, "https://api.mistral.ai/v1");
    defer allocator.free(url);
    try std.testing.expectEqualStrings("https://api.mistral.ai/v1/embeddings", url);
}
