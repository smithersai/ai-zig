const std = @import("std");
const provider_types = @import("provider");

const TranscriptionModelV3 = provider_types.TranscriptionModelV3;

/// Usage information for transcription
pub const TranscriptionUsage = struct {
    duration_seconds: ?f64 = null,
    characters: ?u64 = null,
};

/// A single word with timing information
pub const TranscriptionWord = struct {
    word: []const u8,
    start: f64,
    end: f64,
    confidence: ?f64 = null,
    speaker: ?[]const u8 = null,
};

/// A segment of the transcription
pub const TranscriptionSegment = struct {
    id: ?u32 = null,
    text: []const u8,
    start: f64,
    end: f64,
    words: ?[]const TranscriptionWord = null,
    speaker: ?[]const u8 = null,
    confidence: ?f64 = null,
    language: ?[]const u8 = null,
};

/// Response metadata for transcription
pub const TranscriptionResponseMetadata = struct {
    id: ?[]const u8 = null,
    model_id: []const u8,
    timestamp: ?i64 = null,
    headers: ?std.StringHashMap([]const u8) = null,
};

/// Result of transcribe
pub const TranscribeResult = struct {
    /// The full transcription text
    text: []const u8,

    /// Segments with timing information
    segments: ?[]const TranscriptionSegment = null,

    /// Words with timing information
    words: ?[]const TranscriptionWord = null,

    /// Detected language
    language: ?[]const u8 = null,

    /// Language detection confidence
    language_confidence: ?f64 = null,

    /// Duration of the audio in seconds
    duration_seconds: ?f64 = null,

    /// Usage information
    usage: TranscriptionUsage,

    /// Response metadata
    response: TranscriptionResponseMetadata,

    /// Warnings from the model
    warnings: ?[]const []const u8 = null,

    /// Owns the provider response and the converted segments.
    _arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *TranscribeResult, allocator: std.mem.Allocator) void {
        if (self._arena) |arena| {
            arena.deinit();
        } else if (self.segments) |segments| {
            allocator.free(segments);
        }
        self._arena = null;
        self.segments = null;
    }
};

/// Audio input source
pub const AudioSource = union(enum) {
    /// Raw audio data
    data: AudioData,
    /// URL to audio file. Not downloaded: `transcribe` returns UnsupportedFormat
    url: []const u8,
    /// File path, relative to the working directory
    file: []const u8,
};

pub const AudioData = struct {
    data: []const u8,
    mime_type: []const u8,
};

/// Options for transcribe. Explicit transcription fields take precedence over
/// the same keys in the provider_options object for this call only.
pub const TranscribeOptions = struct {
    /// The transcription model to use
    model: *TranscriptionModelV3,

    /// The audio to transcribe
    audio: AudioSource,

    /// Language of the audio (ISO 639-1 code)
    language: ?[]const u8 = null,

    /// Enable automatic language detection
    detect_language: ?bool = null,

    /// Prompt to guide the transcription
    prompt: ?[]const u8 = null,

    /// Enable word-level timestamps
    timestamps: ?TimestampGranularity = null,

    /// Enable speaker diarization
    diarization: ?bool = null,

    /// Maximum number of speakers (for diarization)
    max_speakers: ?u32 = null,

    /// Output format
    format: TranscriptionFormat = .json,

    /// Temperature for sampling
    temperature: ?f64 = null,

    /// Maximum retries on failure
    max_retries: u32 = 2,

    /// Additional headers
    headers: ?std.StringHashMap([]const u8) = null,

    /// Provider-specific options
    provider_options: ?std.json.Value = null,

    /// Request context for timeout/cancellation
    request_context: ?*const @import("../context.zig").RequestContext = null,

    /// Retry policy for automatic retries
    retry_policy: ?@import("../retry.zig").RetryPolicy = null,

    /// Error diagnostic out-parameter for rich error context on failure.
    error_diagnostic: ?*provider_types.ErrorDiagnostic = null,
};

pub const TimestampGranularity = enum {
    word,
    segment,
};

pub const TranscriptionFormat = enum {
    json,
    text,
    srt,
    vtt,
    verbose_json,
};

/// Error types for transcription
pub const TranscribeError = error{
    ModelError,
    NetworkError,
    InvalidAudio,
    AudioTooLong,
    UnsupportedFormat,
    Cancelled,
    OutOfMemory,
};

/// Transcribe audio using a transcription model
pub fn transcribe(
    allocator: std.mem.Allocator,
    options: TranscribeOptions,
) TranscribeError!TranscribeResult {
    // Check request context for cancellation/timeout
    if (options.request_context) |ctx| {
        if (ctx.isDone()) return TranscribeError.Cancelled;
    }

    var file_bytes: ?[]const u8 = null;
    defer if (file_bytes) |bytes| allocator.free(bytes);

    // Validate input and extract audio data
    const audio_data: provider_types.TranscriptionModelV3CallOptions.AudioData = switch (options.audio) {
        .data => |d| blk: {
            if (d.data.len == 0) return TranscribeError.InvalidAudio;
            break :blk .{ .binary = d.data };
        },
        .url => |u| {
            if (u.len == 0) return TranscribeError.InvalidAudio;
            return TranscribeError.UnsupportedFormat;
        },
        .file => |f| blk: {
            if (f.len == 0) return TranscribeError.InvalidAudio;
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                std.Io.Threaded.global_single_threaded.io(),
                f,
                allocator,
                .unlimited,
            ) catch |err| return switch (err) {
                error.OutOfMemory => TranscribeError.OutOfMemory,
                else => TranscribeError.InvalidAudio,
            };
            file_bytes = bytes;
            if (bytes.len == 0) return TranscribeError.InvalidAudio;
            break :blk .{ .binary = bytes };
        },
    };

    const media_type = switch (options.audio) {
        .data => |d| d.mime_type,
        .file => |path| mediaTypeFromPath(path),
        .url => unreachable,
    };

    // Build call options for the provider
    // Keep the caller's JSON intact. The provider only borrows options while
    // generating the response, just as it borrows the input audio bytes.
    var request_arena = std.heap.ArenaAllocator.init(allocator);
    defer request_arena.deinit();
    const request = request_arena.allocator();
    var provider = provider_types.JsonObject.init(request);
    if (options.provider_options) |raw| {
        const converted = provider_types.JsonValue.fromStdJson(request, raw) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnsupportedFormat,
        };
        switch (converted) {
            .object => |obj| provider = obj,
            .null => {},
            else => return error.UnsupportedFormat,
        }
    }
    if (options.language) |v| try provider.put("language", .{ .string = v });
    if (options.prompt) |v| try provider.put("prompt", .{ .string = v });
    if (options.temperature) |v| try provider.put("temperature", .{ .float = v });
    if (options.timestamps) |v| try provider.put("timestamps", .{ .string = @tagName(v) });
    if (options.detect_language) |v| try provider.put("detect_language", .{ .bool = v });
    if (options.diarization) |v| try provider.put("diarization", .{ .bool = v });
    if (options.max_speakers) |v| try provider.put("max_speakers", .{ .integer = v });
    if (options.format != .json) try provider.put("format", .{ .string = @tagName(options.format) });

    const call_options = provider_types.TranscriptionModelV3CallOptions{
        .audio = audio_data,
        .media_type = media_type,
        .provider_options = if (provider.count() > 0) provider else null,
        .headers = options.headers,
        .error_diagnostic = options.error_diagnostic,
    };

    // Call model.doGenerate
    const CallbackCtx = struct { result: ?TranscriptionModelV3.GenerateResult = null };
    var cb_ctx = CallbackCtx{};
    const ctx_ptr: *anyopaque = @ptrCast(&cb_ctx);

    var result_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer result_arena.deinit();
    const owned = result_arena.allocator();
    options.model.doGenerate(
        call_options,
        owned,
        struct {
            fn onResult(ptr: ?*anyopaque, result: TranscriptionModelV3.GenerateResult) void {
                const ctx: *CallbackCtx = @ptrCast(@alignCast(ptr.?));
                ctx.result = result;
            }
        }.onResult,
        ctx_ptr,
    );

    const gen_success = switch (cb_ctx.result orelse return TranscribeError.ModelError) {
        .success => |s| s,
        .failure => return TranscribeError.ModelError,
    };

    var segments: ?[]const TranscriptionSegment = null;
    if (gen_success.segments.len > 0) {
        const converted = try owned.alloc(TranscriptionSegment, gen_success.segments.len);
        for (gen_success.segments, converted, 0..) |segment, *out, i| {
            out.* = .{
                .id = std.math.cast(u32, i),
                .text = segment.text,
                .start = segment.start_second,
                .end = segment.end_second,
            };
        }
        segments = converted;
    }

    return TranscribeResult{
        ._arena = result_arena,
        .text = gen_success.text,
        .segments = segments,
        .language = gen_success.language,
        .duration_seconds = gen_success.duration_in_seconds,
        .usage = .{
            .duration_seconds = gen_success.duration_in_seconds,
        },
        .response = .{
            .model_id = gen_success.response.model_id,
            .timestamp = gen_success.response.timestamp,
        },
        .warnings = null,
    };
}

fn mediaTypeFromPath(path: []const u8) []const u8 {
    const types = [_]struct { []const u8, []const u8 }{
        .{ ".wav", "audio/wav" },
        .{ ".flac", "audio/flac" },
        .{ ".ogg", "audio/ogg" },
        .{ ".opus", "audio/ogg" },
        .{ ".webm", "audio/webm" },
        .{ ".m4a", "audio/mp4" },
        .{ ".mp4", "audio/mp4" },
        .{ ".aac", "audio/aac" },
    };
    for (types) |entry| {
        if (std.ascii.endsWithIgnoreCase(path, entry[0])) return entry[1];
    }
    return "audio/mpeg";
}

/// Parse an SRT timestamp "HH:MM:SS,mmm" to seconds.
fn parseSrtTimestamp(s: []const u8) ?f64 {
    if (s.len != 12 or s[2] != ':' or s[5] != ':' or s[8] != ',') return null;
    for (s, 0..) |ch, i| {
        if (i != 2 and i != 5 and i != 8 and !std.ascii.isDigit(ch)) return null;
    }
    const hours = std.fmt.parseInt(u32, s[0..2], 10) catch return null;
    const minutes = std.fmt.parseInt(u32, s[3..5], 10) catch return null;
    const seconds = std.fmt.parseInt(u32, s[6..8], 10) catch return null;
    const millis = std.fmt.parseInt(u32, s[9..12], 10) catch return null;
    if (minutes >= 60 or seconds >= 60) return null;
    return @as(f64, @floatFromInt(((hours * 60 + minutes) * 60 + seconds) * 1000 + millis)) / 1000;
}

/// Skip malformed or unfinished cues and resume at the next blank line.
/// The caller owns the returned slice and each segment's text.
pub fn parseSrt(
    allocator: std.mem.Allocator,
    srt_content: []const u8,
) ![]TranscriptionSegment {
    var segments = std.ArrayList(TranscriptionSegment).empty;
    errdefer {
        for (segments.items) |segment| allocator.free(segment.text);
        segments.deinit(allocator);
    }
    var text = std.ArrayList(u8).empty;
    defer text.deinit(allocator);
    // A UTF-8 byte order mark would make the first cue index unparsable.
    const content = std.mem.cutPrefix(u8, srt_content, "\xEF\xBB\xBF") orelse srt_content;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var current: TranscriptionSegment = undefined;
    var state: enum { index, timing, text, skip } = .index;
    while (true) {
        const line = lines.next();
        const trimmed = std.mem.trim(u8, line orelse "", " \r\t");
        if (trimmed.len == 0) {
            if (state == .text and text.items.len != 0) {
                try segments.ensureUnusedCapacity(allocator, 1);
                current.text = try text.toOwnedSlice(allocator);
                segments.appendAssumeCapacity(current);
            }
            if (line == null) break;
            state = .index;
            continue;
        }
        switch (state) {
            .index => {
                state = .skip;
                const idx = std.fmt.parseInt(u32, trimmed, 10) catch continue;
                current = .{ .id = idx, .text = "", .start = 0, .end = 0 };
                state = .timing;
            },
            .timing => {
                state = .skip;
                const pos = std.mem.indexOf(u8, trimmed, " --> ") orelse continue;
                current.start = parseSrtTimestamp(trimmed[0..pos]) orelse continue;
                current.end = parseSrtTimestamp(trimmed[pos + 5 ..]) orelse continue;
                if (current.end < current.start) continue;
                state = .text;
            },
            .text => {
                if (text.items.len > 0) try text.append(allocator, ' ');
                try text.appendSlice(allocator, trimmed);
            },
            .skip => {},
        }
    }
    return segments.toOwnedSlice(allocator);
}

test "TranscribeOptions default values" {
    const model: TranscriptionModelV3 = undefined;
    const options = TranscribeOptions{
        .model = @constCast(&model),
        .audio = .{ .url = "https://example.com/audio.mp3" },
    };
    try std.testing.expect(options.format == .json);
    try std.testing.expect(options.max_retries == 2);
}

test "AudioSource union" {
    const url_source = AudioSource{ .url = "https://example.com/audio.mp3" };
    switch (url_source) {
        .url => |u| try std.testing.expectEqualStrings("https://example.com/audio.mp3", u),
        else => try std.testing.expect(false),
    }

    const data_source = AudioSource{
        .data = .{
            .data = "audio data",
            .mime_type = "audio/mp3",
        },
    };
    switch (data_source) {
        .data => |d| {
            try std.testing.expectEqualStrings("audio data", d.data);
            try std.testing.expectEqualStrings("audio/mp3", d.mime_type);
        },
        else => try std.testing.expect(false),
    }
}

test "transcribe returns text from mock provider" {
    const MockTranscriptionModel = struct {
        const Self = @This();

        const mock_segments = [_]provider_types.TranscriptionSegment{
            .{ .text = "Hello world", .start_second = 0.0, .end_second = 1.5 },
            .{ .text = "How are you", .start_second = 1.5, .end_second = 3.0 },
        };

        pub fn getProvider(_: *const Self) []const u8 {
            return "mock";
        }

        pub fn getModelId(_: *const Self) []const u8 {
            return "mock-transcribe";
        }

        pub fn doGenerate(
            _: *const Self,
            _: provider_types.TranscriptionModelV3CallOptions,
            allocator: std.mem.Allocator,
            callback: *const fn (?*anyopaque, TranscriptionModelV3.GenerateResult) void,
            ctx: ?*anyopaque,
        ) void {
            const text = allocator.dupe(u8, "Hello world How are you") catch |err| return callback(ctx, .{ .failure = err });
            const segments = allocator.dupe(provider_types.TranscriptionSegment, &mock_segments) catch |err| return callback(ctx, .{ .failure = err });
            callback(ctx, .{ .success = .{
                .text = text,
                .segments = segments,
                .language = "en",
                .duration_in_seconds = 3.0,
                .response = .{
                    .timestamp = 1234567890,
                    .model_id = "mock-transcribe",
                },
            } });
        }
    };

    var mock = MockTranscriptionModel{};
    var model = provider_types.asTranscriptionModel(MockTranscriptionModel, &mock);

    var result = try transcribe(std.testing.allocator, .{
        .model = &model,
        .audio = .{ .data = .{ .data = "fake_audio", .mime_type = "audio/mp3" } },
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Hello world How are you", result.text);
    try std.testing.expectEqualStrings("How are you", result.segments.?[1].text);

    // Should have language
    try std.testing.expectEqualStrings("en", result.language.?);

    // Should have duration
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), result.duration_seconds.?, 0.001);

    // Should have model ID from provider
    try std.testing.expectEqualStrings("mock-transcribe", result.response.model_id);
}

test "parseSrt keeps the first cue after a UTF-8 byte order mark" {
    const segments = try parseSrt(std.testing.allocator, "\xEF\xBB\xBF1\n00:00:00,000 --> 00:00:01,000\nHello\n");
    defer {
        for (segments) |segment| std.testing.allocator.free(segment.text);
        std.testing.allocator.free(segments);
    }
    try std.testing.expectEqual(@as(usize, 1), segments.len);
    try std.testing.expectEqualStrings("Hello", segments[0].text);
}

test "parseSrt parses SRT format correctly" {
    const srt_content =
        \\1
        \\00:00:00,000 --> 00:00:02,500
        \\Hello world
        \\
        \\2
        \\00:00:02,500 --> 00:00:05,000
        \\How are you
        \\
    ;

    const segments = try parseSrt(std.testing.allocator, srt_content);
    defer {
        for (segments) |seg| {
            std.testing.allocator.free(seg.text);
        }
        std.testing.allocator.free(segments);
    }

    try std.testing.expectEqual(@as(usize, 2), segments.len);

    try std.testing.expectEqualStrings("Hello world", segments[0].text);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), segments[0].start, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), segments[0].end, 0.001);
    try std.testing.expectEqual(@as(?u32, 1), segments[0].id);

    try std.testing.expectEqualStrings("How are you", segments[1].text);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), segments[1].start, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), segments[1].end, 0.001);
    try std.testing.expectEqual(@as(?u32, 2), segments[1].id);
}
