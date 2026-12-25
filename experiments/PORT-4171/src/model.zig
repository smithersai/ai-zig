const std = @import("std");
const sdk = @import("provider");
const lm = sdk.language_model;
const HttpClient = @import("provider-utils").HttpClient;
const compat = @import("openai-compatible");
const FireworksProvider = @import("fireworks").FireworksProvider;
const assembler = @import("assembler.zig");

pub const Dispatch = assembler.Dispatch;
pub const ScanDecoder = @import("scan_decoder.zig").ScanDecoder;
pub const DomDecoder = @import("dom_decoder.zig").DomDecoder;

/// A Fireworks chat model whose `doStream` works.
///
/// The shipped model still builds every request: its transport is intercepted, so
/// messages, tools and settings are encoded by the same code as `doGenerate`.
/// The provider's `api_key` and `headers` settings are applied to both calls.
pub fn StreamingModel(comptime Decoder: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        provider: *FireworksProvider,
        base: compat.OpenAICompatibleChatLanguageModel,
        dispatch: Dispatch,

        pub fn init(provider: *FireworksProvider, model_id: []const u8, dispatch: Dispatch) Self {
            return .{
                .allocator = provider.allocator,
                .provider = provider,
                .base = provider.languageModel(model_id),
                .dispatch = dispatch,
            };
        }

        /// Borrows `self`, which must outlive the returned interface.
        pub fn asLanguageModel(self: *Self) lm.LanguageModelV3 {
            return .{ .impl = self, .vtable = &.{
                .getProvider = getProvider,
                .getModelId = getModelId,
                .getSupportedUrls = getSupportedUrls,
                .doGenerate = doGenerate,
                .doStream = doStream,
            } };
        }

        fn cast(impl: *anyopaque) *Self {
            return @ptrCast(@alignCast(impl));
        }
        fn getProvider(impl: *anyopaque) []const u8 {
            return cast(impl).base.getProvider();
        }
        fn getModelId(impl: *anyopaque) []const u8 {
            return cast(impl).base.getModelId();
        }
        fn getSupportedUrls(impl: *anyopaque, a: std.mem.Allocator, cb: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void, ctx: ?*anyopaque) void {
            const base = cast(impl).base.asLanguageModel();
            base.getSupportedUrls(a, cb, ctx);
        }

        fn doGenerate(impl: *anyopaque, options: lm.LanguageModelV3CallOptions, a: std.mem.Allocator, cb: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void, ctx: ?*anyopaque) void {
            const self = cast(impl);
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            var with_headers = options;
            with_headers.headers = self.mergeHeaders(arena.allocator(), options.headers) catch |err| return cb(ctx, .{ .failure = err });
            self.base.doGenerate(with_headers, a, cb, ctx);
        }

        fn doStream(impl: *anyopaque, options: lm.LanguageModelV3CallOptions, _: std.mem.Allocator, out: lm.LanguageModelV3.StreamCallbacks) void {
            const self = cast(impl);
            const real = self.base.config.http_client orelse return out.on_error(out.ctx, error.NoHttpClient);
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            if (options.error_diagnostic) |d| d.* = .{ .provider = self.base.getProvider() };

            var sink: assembler.Assembler = .{ .allocator = self.allocator, .out = out, .dispatch = self.dispatch };
            defer sink.deinit();
            var call: Call = .{ .real = real, .sink = &sink, .decoder = .init(self.allocator, &sink), .arena = arena.allocator(), .diagnostic = options.error_diagnostic };
            defer call.decoder.deinit();

            var quiet = options;
            quiet.error_diagnostic = null;
            quiet.headers = self.mergeHeaders(arena.allocator(), options.headers) catch |err| return sink.fail(err);
            var base = self.base;
            base.config.http_client = .{ .impl = &call, .vtable = &Call.vtable };
            base.doGenerate(quiet, arena.allocator(), Call.onBuilt, &call);
        }

        /// Later sources win: `api_key`, then `headers`, then the call's own headers.
        fn mergeHeaders(self: *Self, a: std.mem.Allocator, call: ?std.StringHashMap([]const u8)) !std.StringHashMap([]const u8) {
            var merged: std.StringHashMap([]const u8) = .init(a);
            if (self.provider.settings.api_key) |key|
                try merged.put("Authorization", try std.fmt.allocPrint(a, "Bearer {s}", .{key}));
            for ([_]?std.StringHashMap([]const u8){ self.provider.settings.headers, call }) |source| {
                var it = (source orelse continue).iterator();
                while (it.next()) |entry| {
                    var keys = merged.keyIterator();
                    while (keys.next()) |k| if (std.ascii.eqlIgnoreCase(k.*, entry.key_ptr.*)) {
                        _ = merged.remove(k.*);
                        break;
                    };
                    try merged.put(entry.key_ptr.*, entry.value_ptr.*);
                }
            }
            return merged;
        }

        /// Stands in for the HTTP client during one call, and turns the request the
        /// shipped model has built into a streaming one.
        const Call = struct {
            real: HttpClient,
            sink: *assembler.Assembler,
            decoder: Decoder,
            arena: std.mem.Allocator,
            diagnostic: ?*sdk.ErrorDiagnostic,
            sent: bool = false,
            status: u16 = 200,
            error_body: std.ArrayList(u8) = .empty,

            const vtable: HttpClient.VTable = .{ .request = request, .requestStreaming = unused, .cancel = null };

            fn from(ctx: ?*anyopaque) *Call {
                return @ptrCast(@alignCast(ctx.?));
            }

            fn unused(_: *anyopaque, _: HttpClient.Request, _: std.mem.Allocator, _: HttpClient.StreamCallbacks) void {
                unreachable;
            }

            /// The shipped model reports `NoResponse` once its request was taken
            /// over; only a failure to build the request matters here.
            fn onBuilt(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
                const self = from(ctx);
                if (!self.sent) self.sink.fail(if (result == .failure) result.failure else error.NoResponse);
            }

            fn request(impl: *anyopaque, req: HttpClient.Request, a: std.mem.Allocator, _: *const fn (?*anyopaque, HttpClient.Response) void, _: *const fn (?*anyopaque, HttpClient.HttpError) void, _: ?*anyopaque) void {
                const self = from(impl);
                self.sent = true;
                var streaming = req;
                const body = req.body orelse return self.sink.fail(error.InvalidRequest);
                if (body.len < 2 or body[0] != '{') return self.sink.fail(error.InvalidRequest);
                streaming.body = std.fmt.allocPrint(a, "{{\"stream\":true,{s}", .{body[1..]}) catch |err| return self.sink.fail(err);
                self.sink.out.on_part(self.sink.out.ctx, .{ .stream_start = .{ .warnings = &.{} } });
                self.real.requestStreaming(streaming, a, .{ .ctx = self, .on_headers = onHeaders, .on_chunk = onChunk, .on_complete = onComplete, .on_error = onError });
            }

            fn onHeaders(ctx: ?*anyopaque, status: u16, headers: []const HttpClient.Header) void {
                const self = from(ctx);
                self.status = status;
                // The SDK's client hands over compressed bytes as they are.
                for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "content-encoding") and !std.ascii.eqlIgnoreCase(h.value, "identity"))
                    return self.sink.fail(error.UnsupportedContentEncoding);
            }

            fn onChunk(ctx: ?*anyopaque, bytes: []const u8) void {
                const self = from(ctx);
                if (self.sink.closed) return;
                if (self.status < 200 or self.status > 299) {
                    const room = 64 * 1024 - @min(self.error_body.items.len, 64 * 1024);
                    self.error_body.appendSlice(self.arena, bytes[0..@min(room, bytes.len)]) catch |err| self.sink.fail(err);
                    return;
                }
                self.decoder.feed(bytes) catch |err| self.sink.fail(err);
            }

            fn onComplete(ctx: ?*anyopaque) void {
                const self = from(ctx);
                if (self.sink.closed) return;
                if (self.status < 200 or self.status > 299) {
                    if (self.diagnostic) |d| d.populateFromResponse(self.status, self.error_body.items);
                    return self.sink.fail(error.ApiCallError);
                }
                self.sink.finish();
            }

            fn onError(ctx: ?*anyopaque, err: HttpClient.HttpError) void {
                const self = from(ctx);
                if (self.sink.closed) return;
                if (self.diagnostic) |d| {
                    d.kind = if (err.kind == .timeout) .timeout else .network;
                    d.is_retryable = err.isRetryable();
                    d.setMessage(err.message);
                }
                self.sink.fail(error.ApiCallError);
            }
        };
    };
}
