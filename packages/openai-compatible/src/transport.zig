const std = @import("std");
const sdk = @import("provider");
const HttpClient = @import("provider-utils").HttpClient;
const Config = @import("openai-compatible-config.zig").OpenAICompatibleConfig;

// The transport owns the response body until its callback returns. Parse and
// copy borrowed JSON strings into the request arena while it is still valid.
pub fn postJson(
    comptime Response: type,
    arena: std.mem.Allocator,
    config: *const Config,
    url: []const u8,
    body: anytype,
    extra_headers: ?std.StringHashMap([]const u8),
    diagnostic: ?*sdk.ErrorDiagnostic,
) !Response {
    const client = config.http_client orelse return error.NoHttpClient;
    var headers = if (config.headers_fn) |get| try get(config, arena) else std.StringHashMap([]const u8).init(arena);
    defer headers.deinit();
    if (extra_headers) |extra| {
        var it = extra.iterator();
        while (it.next()) |entry| {
            var existing = headers.keyIterator();
            while (existing.next()) |key| {
                if (std.ascii.eqlIgnoreCase(key.*, entry.key_ptr.*)) {
                    _ = headers.remove(key.*);
                    break;
                }
            }
            try headers.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    var names = headers.keyIterator();
    while (names.next()) |key| {
        if (std.ascii.eqlIgnoreCase(key.*, "content-type")) break;
    } else try headers.put("Content-Type", "application/json");

    const Context = struct {
        allocator: std.mem.Allocator,
        diag: ?*sdk.ErrorDiagnostic,
        result: anyerror!Response = error.NoResponse,

        fn receive(ctx: ?*anyopaque, response: HttpClient.Response) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!response.isSuccess()) {
                if (self.diag) |d| d.populateFromResponse(response.status_code, response.body);
                self.result = error.ApiCallError;
                return;
            }
            self.result = std.json.parseFromSliceLeaky(Response, self.allocator, response.body, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidResponse,
            };
        }

        fn fail(ctx: ?*anyopaque, err: HttpClient.HttpError) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.diag) |d| {
                d.kind = if (err.kind == .timeout) .timeout else .network;
                d.status_code = err.status_code;
                d.is_retryable = err.isRetryable();
                d.setMessage(err.message);
                if (err.response_body) |data| d.setResponseBody(data);
            }
            self.result = error.ApiCallError;
        }
    };
    if (diagnostic) |d| d.* = .{ .provider = config.provider };
    var data: Context = .{ .allocator = arena, .diag = diagnostic };
    const json = try std.json.Stringify.valueAlloc(arena, body, .{});
    try client.post(url, headers, json, arena, Context.receive, Context.fail, &data);
    return data.result;
}
