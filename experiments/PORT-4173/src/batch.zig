const std = @import("std");
const HttpClient = @import("provider-utils").HttpClient;
const http = @import("http.zig");

/// Best improvement on the current stack: finish the pre-recorded v2 flow
/// (upload, create, poll) on the SDK's existing buffered HttpClient.
pub const Options = struct {
    base_url: []const u8,
    api_key: []const u8,
    sample_rate: u32,
    poll_ms: i64 = 100,
    max_polls: u32 = 36_000,
    attempts: u32 = 5,
};

const boundary = "zig-gladia-port-4173";

/// Transcribe mono 16-bit PCM. Everything returned is arena-owned.
pub fn transcribePcm(client: HttpClient, arena: std.mem.Allocator, io: std.Io, options: Options, pcm: []const u8) !http.Transcript {
    const body = try uploadBody(arena, options.sample_rate, pcm);
    const upload = try std.fmt.allocPrint(arena, "{s}/v2/upload", .{options.base_url});
    const audio = try retryJson(struct { audio_url: []const u8 }, client, arena, io, options, upload, "multipart/form-data; boundary=" ++ boundary, body);
    const create = try std.fmt.allocPrint(arena, "{s}/v2/pre-recorded", .{options.base_url});
    const request = try std.json.Stringify.valueAlloc(arena, .{ .audio_url = audio.audio_url }, .{});
    const job = try retryJson(struct { result_url: []const u8 }, client, arena, io, options, create, "application/json", request);
    return http.pollTranscript(client, arena, io, job.result_url, options.api_key, options.poll_ms, options.max_polls);
}

fn uploadBody(arena: std.mem.Allocator, rate: u32, pcm: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, pcm.len + 512);
    const w = &out.writer;
    try w.writeAll("--" ++ boundary ++ "\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n");
    const data_len: u32 = std.math.cast(u32, pcm.len) orelse return error.AudioTooLong;
    try w.writeAll("RIFF");
    try w.writeInt(u32, std.math.add(u32, 36, data_len) catch return error.AudioTooLong, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little); // PCM
    try w.writeInt(u16, 1, .little); // mono
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * 2, .little);
    try w.writeInt(u16, 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_len, .little);
    try w.writeAll(pcm);
    try w.writeAll("\r\n--" ++ boundary ++ "--\r\n");
    return out.written();
}

fn retryJson(
    comptime T: type,
    client: HttpClient,
    arena: std.mem.Allocator,
    io: std.Io,
    options: Options,
    url: []const u8,
    content_type: []const u8,
    body: []const u8,
) !T {
    var last: anyerror = error.HttpFailed;
    for (0..options.attempts) |attempt| {
        if (attempt > 0) try std.Io.sleep(io, .fromMilliseconds(@as(i64, 200) << @intCast(attempt - 1)), .awake);
        const reply = http.send(client, arena, .POST, url, options.api_key, content_type, body) catch |err| {
            last = err;
            continue;
        };
        if (reply.status / 100 == 2)
            return std.json.parseFromSliceLeaky(T, arena, reply.body, .{ .ignore_unknown_fields = true });
        last = error.HttpStatus;
        if (reply.status < 500 and reply.status != 429 and reply.status != 408) break;
    }
    return last;
}
