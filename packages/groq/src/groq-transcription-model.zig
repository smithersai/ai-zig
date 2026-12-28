const std = @import("std");

const config_mod = @import("groq-config.zig");
const utils = @import("provider-utils");

/// Groq Transcription Model
pub const GroqTranscriptionModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.GroqConfig,

    /// Create a new Groq transcription model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.GroqConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
            .config = config,
        };
    }

    /// Get the model ID
    pub fn getModelId(self: *const Self) []const u8 {
        return self.model_id;
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        return self.config.provider;
    }

    /// Transcription result
    pub const TranscriptionResult = struct {
        text: []const u8,
        segments: ?[]const Segment = null,
        language: ?[]const u8 = null,
        duration: ?f64 = null,

        /// Release a successful doTranscribe result with its result allocator.
        pub fn deinit(self: *TranscriptionResult, allocator: std.mem.Allocator) void {
            allocator.free(self.text);
            if (self.language) |language| allocator.free(language);
            if (self.segments) |segments| {
                for (segments) |segment| allocator.free(segment.text);
                allocator.free(segments);
            }
            self.* = undefined;
        }

        fn clone(self: TranscriptionResult, allocator: std.mem.Allocator) !TranscriptionResult {
            var copy: TranscriptionResult = .{ .text = try allocator.dupe(u8, self.text), .duration = self.duration };
            errdefer copy.deinit(allocator);
            if (self.language) |language| copy.language = try allocator.dupe(u8, language);
            if (self.segments) |segments| {
                const owned = try allocator.alloc(Segment, segments.len);
                var filled: usize = 0;
                errdefer {
                    for (owned[0..filled]) |segment| allocator.free(segment.text);
                    allocator.free(owned);
                }
                for (segments, owned) |segment, *item| {
                    item.* = segment;
                    item.text = try allocator.dupe(u8, segment.text);
                    filled += 1;
                }
                copy.segments = owned;
            }
            return copy;
        }
    };

    /// Transcription segment
    pub const Segment = struct {
        id: usize,
        start: f64,
        end: f64,
        text: []const u8,
    };

    /// Transcription options
    pub const TranscriptionOptions = struct {
        /// Container name used in the multipart filename.
        file_type: enum { flac, mp3, mp4, mpeg, mpga, m4a, ogg, wav, webm } = .mp3,

        /// The language of the audio (ISO 639-1)
        language: ?[]const u8 = null,

        /// The format of the transcript output
        response_format: ?ResponseFormat = null,

        /// Temperature for sampling
        temperature: ?f32 = null,

        /// A prompt to guide the transcription
        prompt: ?[]const u8 = null,
    };

    /// Response format options
    pub const ResponseFormat = enum {
        json,
        text,
        srt,
        verbose_json,
        vtt,

        pub fn toString(self: ResponseFormat) []const u8 {
            return switch (self) {
                .json => "json",
                .text => "text",
                .srt => "srt",
                .verbose_json => "verbose_json",
                .vtt => "vtt",
            };
        }
    };

    /// Transcribe audio
    pub fn doTranscribe(
        self: *Self,
        audio_data: []const u8,
        options: TranscriptionOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?TranscriptionResult, ?anyerror, ?*anyopaque) void,
        callback_context: ?*anyopaque,
    ) void {
        const result = self.transcribe(audio_data, options, result_allocator) catch |err| {
            callback(null, err, callback_context);
            return;
        };
        callback(result, null, callback_context);
    }

    fn field(writer: *std.Io.Writer, boundary: []const u8, name: []const u8, value: []const u8) !void {
        try writer.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ boundary, name, value });
    }

    fn transcribe(self: *Self, audio: []const u8, options: TranscriptionOptions, result_allocator: std.mem.Allocator) !TranscriptionResult {
        const format = options.response_format orelse .json;
        if (format == .srt or format == .vtt) return error.UnsupportedResponseFormat;
        if (audio.len == 0) return error.MissingAudio;
        const client = self.config.http_client orelse return error.NoHttpClient;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const url = try config_mod.buildTranscriptionsUrl(allocator, self.config.base_url);
        const boundary = try utils.generateUuidLike(allocator);
        var form: std.Io.Writer.Allocating = .init(allocator);
        const writer = &form.writer;
        try field(writer, boundary, "model", self.model_id);
        try field(writer, boundary, "response_format", format.toString());
        if (options.language) |language| try field(writer, boundary, "language", language);
        if (options.prompt) |prompt| try field(writer, boundary, "prompt", prompt);
        if (options.temperature) |temp| try field(writer, boundary, "temperature", try std.fmt.allocPrint(allocator, "{d}", .{temp}));
        try writer.print("--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.{s}\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ boundary, @tagName(options.file_type) });
        try writer.writeAll(audio);
        try writer.print("\r\n--{s}--\r\n", .{boundary});

        var headers = if (self.config.headers_fn) |get| try get(&self.config, allocator) else std.StringHashMap([]const u8).init(allocator);
        if (self.config.headers_fn == null) {
            if (self.config.api_key) |key| try headers.put("Authorization", try std.fmt.allocPrint(allocator, "Bearer {s}", .{key}));
        }
        if (self.config.headers) |extra| try utils.mergeHeaders(&headers, extra);
        var multipart = std.StringHashMap([]const u8).init(allocator);
        try multipart.put("Content-Type", try std.fmt.allocPrint(allocator, "multipart/form-data; boundary={s}", .{boundary}));
        try utils.mergeHeaders(&headers, multipart);
        const bytes = try utils.postForBody(client, url, headers, form.written(), allocator, self.config.provider, null);
        if (format == .text) return .{ .text = try result_allocator.dupe(u8, bytes) };
        const parsed = std.json.parseFromSliceLeaky(TranscriptionResult, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        return parsed.clone(result_allocator);
    }
};

test "GroqTranscriptionModel init" {
    const allocator = std.testing.allocator;

    var model = GroqTranscriptionModel.init(
        allocator,
        "whisper-large-v3-turbo",
        .{ .base_url = "https://api.groq.com/openai/v1" },
    );

    try std.testing.expectEqualStrings("whisper-large-v3-turbo", model.getModelId());
}

test "GroqTranscriptionModel init with custom config" {
    const allocator = std.testing.allocator;

    var model = GroqTranscriptionModel.init(
        allocator,
        "custom-model",
        .{
            .provider = "groq.transcription.custom",
            .base_url = "https://custom.groq.com",
        },
    );

    try std.testing.expectEqualStrings("custom-model", model.getModelId());
    try std.testing.expectEqualStrings("groq.transcription.custom", model.getProvider());
}

test "GroqTranscriptionModel getModelId and getProvider" {
    const allocator = std.testing.allocator;

    var model = GroqTranscriptionModel.init(
        allocator,
        "whisper-large-v3",
        .{},
    );

    try std.testing.expectEqualStrings("whisper-large-v3", model.getModelId());
    try std.testing.expectEqualStrings("groq", model.getProvider());
}

test "GroqTranscriptionModel multiple instances" {
    const allocator = std.testing.allocator;

    var model1 = GroqTranscriptionModel.init(allocator, "whisper-large-v3-turbo", .{});
    var model2 = GroqTranscriptionModel.init(allocator, "whisper-large-v3", .{});

    try std.testing.expectEqualStrings("whisper-large-v3-turbo", model1.getModelId());
    try std.testing.expectEqualStrings("whisper-large-v3", model2.getModelId());

    try std.testing.expectEqualStrings("groq", model1.getProvider());
    try std.testing.expectEqualStrings("groq", model2.getProvider());
}

test "GroqTranscriptionModel ResponseFormat toString" {
    try std.testing.expectEqualStrings("json", GroqTranscriptionModel.ResponseFormat.json.toString());
    try std.testing.expectEqualStrings("text", GroqTranscriptionModel.ResponseFormat.text.toString());
    try std.testing.expectEqualStrings("srt", GroqTranscriptionModel.ResponseFormat.srt.toString());
    try std.testing.expectEqualStrings("verbose_json", GroqTranscriptionModel.ResponseFormat.verbose_json.toString());
    try std.testing.expectEqualStrings("vtt", GroqTranscriptionModel.ResponseFormat.vtt.toString());
}

test "GroqTranscriptionModel ResponseFormat enum values" {
    const json = GroqTranscriptionModel.ResponseFormat.json;
    const text = GroqTranscriptionModel.ResponseFormat.text;
    const srt = GroqTranscriptionModel.ResponseFormat.srt;
    const verbose_json = GroqTranscriptionModel.ResponseFormat.verbose_json;
    const vtt = GroqTranscriptionModel.ResponseFormat.vtt;

    try std.testing.expect(json != text);
    try std.testing.expect(text != srt);
    try std.testing.expect(srt != verbose_json);
    try std.testing.expect(verbose_json != vtt);
}

test "GroqTranscriptionModel TranscriptionOptions default values" {
    const options = GroqTranscriptionModel.TranscriptionOptions{};

    try std.testing.expect(options.language == null);
    try std.testing.expect(options.response_format == null);
    try std.testing.expect(options.temperature == null);
    try std.testing.expect(options.prompt == null);
}

test "GroqTranscriptionModel TranscriptionOptions with custom values" {
    const options = GroqTranscriptionModel.TranscriptionOptions{
        .language = "en",
        .response_format = .verbose_json,
        .temperature = 0.5,
        .prompt = "Transcribe this audio",
    };

    try std.testing.expect(options.language != null);
    try std.testing.expectEqualStrings("en", options.language.?);
    try std.testing.expect(options.response_format != null);
    try std.testing.expectEqual(GroqTranscriptionModel.ResponseFormat.verbose_json, options.response_format.?);
    try std.testing.expect(options.temperature != null);
    try std.testing.expectEqual(@as(f32, 0.5), options.temperature.?);
    try std.testing.expect(options.prompt != null);
    try std.testing.expectEqualStrings("Transcribe this audio", options.prompt.?);
}

test "GroqTranscriptionModel Segment structure" {
    const segment = GroqTranscriptionModel.Segment{
        .id = 1,
        .start = 0.0,
        .end = 5.5,
        .text = "Hello world",
    };

    try std.testing.expectEqual(@as(usize, 1), segment.id);
    try std.testing.expectEqual(@as(f64, 0.0), segment.start);
    try std.testing.expectEqual(@as(f64, 5.5), segment.end);
    try std.testing.expectEqualStrings("Hello world", segment.text);
}

test "GroqTranscriptionModel TranscriptionResult structure" {
    const segments = [_]GroqTranscriptionModel.Segment{
        .{
            .id = 0,
            .start = 0.0,
            .end = 2.5,
            .text = "First segment",
        },
        .{
            .id = 1,
            .start = 2.5,
            .end = 5.0,
            .text = "Second segment",
        },
    };

    const result = GroqTranscriptionModel.TranscriptionResult{
        .text = "Full transcription text",
        .segments = &segments,
        .language = "en",
        .duration = 5.0,
    };

    try std.testing.expectEqualStrings("Full transcription text", result.text);
    try std.testing.expect(result.segments != null);
    try std.testing.expect(result.segments.?.len == 2);
    try std.testing.expect(result.language != null);
    try std.testing.expectEqualStrings("en", result.language.?);
    try std.testing.expect(result.duration != null);
    try std.testing.expectEqual(@as(f64, 5.0), result.duration.?);
}

test "GroqTranscriptionModel TranscriptionResult minimal" {
    const result = GroqTranscriptionModel.TranscriptionResult{
        .text = "Basic transcription",
        .segments = null,
        .language = null,
        .duration = null,
    };

    try std.testing.expectEqualStrings("Basic transcription", result.text);
    try std.testing.expect(result.segments == null);
    try std.testing.expect(result.language == null);
    try std.testing.expect(result.duration == null);
}

test "GroqTranscriptionModel different response formats" {
    const formats = [_]GroqTranscriptionModel.ResponseFormat{
        .json,
        .text,
        .srt,
        .verbose_json,
        .vtt,
    };

    for (formats) |format| {
        const str = format.toString();
        try std.testing.expect(str.len > 0);
    }
}

test "GroqTranscriptionModel TranscriptionOptions with various languages" {
    const languages = [_][]const u8{
        "en", // English
        "es", // Spanish
        "fr", // French
        "de", // German
        "zh", // Chinese
        "ja", // Japanese
    };

    for (languages) |lang| {
        const options = GroqTranscriptionModel.TranscriptionOptions{
            .language = lang,
        };
        try std.testing.expect(options.language != null);
        try std.testing.expectEqualStrings(lang, options.language.?);
    }
}

test "Groq transcription sends distinct audio bytes and returns the matching response" {
    const Capture = struct {
        result: ?GroqTranscriptionModel.TranscriptionResult = null,
        failure: ?anyerror = null,

        fn receive(result: ?GroqTranscriptionModel.TranscriptionResult, err: ?anyerror, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(self.result == null and self.failure == null);
            self.result = result;
            self.failure = err;
        }
    };
    const allocator = std.testing.allocator;
    var mock = utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    var provider = @import("groq-provider.zig").createGroqWithSettings(allocator, .{
        .api_key = "fixture",
        .base_url = "https://fixture.invalid/v1",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var model = provider.transcriptionModel("whisper-large-v3");
    mock.setResponse(.{ .body =
        \\{"text":"first","language":"en","duration":1.5,"segments":[{"id":0,"start":0,"end":1.5,"text":"first","extra":true}]}
    });
    var first = Capture{};
    model.doTranscribe("RIFF\x00\xff", .{
        .file_type = .wav,
        .response_format = .verbose_json,
        .language = "en",
        .prompt = "Listen",
        .temperature = 0.25,
    }, allocator, Capture.receive, &first);
    if (first.failure) |err| return err;
    defer first.result.?.deinit(allocator);
    try std.testing.expectEqual(1, mock.requestCount());
    try std.testing.expectEqualStrings("first", first.result.?.text);
    try std.testing.expectEqualStrings("first", first.result.?.segments.?[0].text);
    try std.testing.expectEqualStrings("en", first.result.?.language.?);
    try std.testing.expectEqual(1.5, first.result.?.duration.?);
    const sent = mock.lastRequest().?;
    try std.testing.expectEqualStrings("https://fixture.invalid/v1/audio/transcriptions", sent.url);
    try std.testing.expectEqualStrings("Bearer fixture", sent.header("authorization").?);
    const prefix = "multipart/form-data; boundary=";
    const content_type = sent.header("Content-Type").?;
    try std.testing.expect(std.mem.startsWith(u8, content_type, prefix));
    const body = sent.body.?;
    try std.testing.expect(std.mem.indexOf(u8, body, content_type[prefix.len..]) != null);
    for ([_][]const u8{ "audio.wav", "RIFF\x00\xff", "whisper-large-v3", "verbose_json", "Listen", "0.25" }) |value| {
        try std.testing.expect(std.mem.indexOf(u8, body, value) != null);
    }

    mock.setResponse(.{ .body = "second" });
    var second = Capture{};
    model.doTranscribe("ID3\x00", .{ .response_format = .text }, allocator, Capture.receive, &second);
    if (second.failure) |err| return err;
    defer second.result.?.deinit(allocator);
    try std.testing.expectEqual(2, mock.requestCount());
    try std.testing.expectEqualStrings("second", second.result.?.text);
    try std.testing.expect(std.mem.indexOf(u8, mock.lastRequest().?.body.?, "ID3\x00") != null);
    mock.setResponse(.{ .status_code = 429 });
    var failed = Capture{};
    model.doTranscribe("audio", .{}, allocator, Capture.receive, &failed);
    try std.testing.expectEqual(error.ApiCallError, failed.failure.?);
    try std.testing.expect(failed.result == null);
}

test "Groq transcription rejects unavailable formats and malformed responses" {
    const allocator = std.testing.allocator;
    var mock = utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    var model = GroqTranscriptionModel.init(allocator, "fixture", .{ .http_client = mock.asInterface() });
    try std.testing.expectError(error.UnsupportedResponseFormat, model.transcribe("audio", .{ .response_format = .srt }, allocator));
    try std.testing.expectError(error.UnsupportedResponseFormat, model.transcribe("audio", .{ .response_format = .vtt }, allocator));
    try std.testing.expectError(error.MissingAudio, model.transcribe("", .{}, allocator));
    try std.testing.expectEqual(0, mock.requestCount());
    mock.setResponse(.{ .body = "{}" });
    try std.testing.expectError(error.InvalidResponse, model.transcribe("audio", .{}, allocator));
    model.config.http_client = null;
    try std.testing.expectError(error.NoHttpClient, model.transcribe("audio", .{}, allocator));
}

test "Groq transcription releases partially copied segment metadata" {
    const Fixture = struct {
        fn check(allocator: std.mem.Allocator) !void {
            const result: GroqTranscriptionModel.TranscriptionResult = .{
                .text = "one two",
                .language = "en",
                .segments = &.{
                    .{ .id = 0, .start = 0, .end = 1, .text = "one" },
                    .{ .id = 1, .start = 1, .end = 2, .text = "two" },
                },
            };
            var copy = try result.clone(allocator);
            defer copy.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.check, .{});
}
