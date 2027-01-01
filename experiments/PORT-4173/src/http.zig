const std = @import("std");
const HttpClient = @import("provider-utils").HttpClient;

pub const Reply = struct {
    status: u16,
    /// Owned by the allocator passed to `send`.
    body: []const u8,
};

const Capture = struct {
    allocator: std.mem.Allocator,
    result: anyerror!Reply = error.NoResponse,

    fn onResponse(ptr: ?*anyopaque, r: HttpClient.Response) void {
        const self: *Capture = @ptrCast(@alignCast(ptr.?));
        const body = self.allocator.dupe(u8, r.body) catch |err| {
            self.result = err;
            return;
        };
        self.result = .{ .status = r.status_code, .body = body };
    }

    fn onError(ptr: ?*anyopaque, _: HttpClient.HttpError) void {
        const self: *Capture = @ptrCast(@alignCast(ptr.?));
        self.result = error.HttpFailed;
    }
};

/// Synchronous request through the SDK's injectable HttpClient. Response
/// bodies are only valid during the SDK callback, hence the copy.
pub fn send(
    client: HttpClient,
    arena: std.mem.Allocator,
    method: HttpClient.Method,
    url: []const u8,
    api_key: []const u8,
    content_type: ?[]const u8,
    body: ?[]const u8,
) !Reply {
    var headers: [2]HttpClient.Header = .{
        .{ .name = "x-gladia-key", .value = api_key },
        .{ .name = "content-type", .value = content_type orelse "" },
    };
    var capture = Capture{ .allocator = arena };
    client.request(.{
        .method = method,
        .url = url,
        .headers = headers[0..if (content_type == null) 1 else 2],
        .body = body,
    }, arena, Capture.onResponse, Capture.onError, &capture);
    return capture.result;
}

const Word = @import("timeline.zig").Word;
pub const Utterance = struct { text: []const u8, start: f64, end: f64, words: []const Word = &.{} };
const Job = struct {
    status: []const u8,
    result: ?struct { transcription: ?struct { full_transcript: []const u8, utterances: []const Utterance = &.{} } = null } = null,
};

pub const Transcript = struct { text: []const u8, utterances: []const Utterance };

/// Poll a job resource until done. All returned memory is arena-owned.
pub fn pollTranscript(
    client: HttpClient,
    arena: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    api_key: []const u8,
    interval_ms: i64,
    max_polls: u32,
) !Transcript {
    var failures: u32 = 0;
    for (0..max_polls) |_| {
        if (send(client, arena, .GET, url, api_key, null, null)) |reply| {
            if (reply.status == 200) {
                const job = try std.json.parseFromSliceLeaky(Job, arena, reply.body, .{ .ignore_unknown_fields = true });
                if (std.mem.eql(u8, job.status, "error")) return error.JobFailed;
                if (std.mem.eql(u8, job.status, "done")) {
                    const result = job.result orelse return error.BadResponse;
                    const t = result.transcription orelse return error.BadResponse;
                    return .{ .text = t.full_transcript, .utterances = t.utterances };
                }
            } else if (reply.status < 500 and reply.status != 429 and reply.status != 408) return error.HttpStatus;
        } else |err| {
            failures += 1;
            if (failures > 10) return err;
        }
        try std.Io.sleep(io, .fromMilliseconds(interval_ms), .awake);
    }
    return error.Timeout;
}
