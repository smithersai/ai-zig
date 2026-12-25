const std = @import("std");
const ErrorDiagnostic = @import("provider").ErrorDiagnostic;
const provider_utils = @import("provider-utils");
const HttpClient = provider_utils.HttpClient;

/// Configuration for Google Generative AI API
pub const GoogleGenerativeAIConfig = struct {
    /// Provider name
    provider: []const u8 = "google.generative-ai",

    /// Base URL for API calls
    base_url: []const u8 = default_base_url,

    /// Function to get headers.
    /// Caller owns the returned HashMap and must call deinit() when done.
    headers_fn: ?*const fn (*const GoogleGenerativeAIConfig, std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) = null,

    /// API key, used instead of the environment
    api_key: ?[]const u8 = null,

    /// Extra headers, which replace the ones from `headers_fn`
    headers: ?std.StringHashMap([]const u8) = null,

    /// Custom HTTP client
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

/// Default base URL for Google Generative AI API
pub const default_base_url = "https://generativelanguage.googleapis.com/v1beta";

/// API version string
pub const google_ai_version = "v1beta";

test "GoogleGenerativeAIConfig defaults" {
    const config = GoogleGenerativeAIConfig{};
    try std.testing.expectEqualStrings("google.generative-ai", config.provider);
    try std.testing.expectEqualStrings(default_base_url, config.base_url);
}
