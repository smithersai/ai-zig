//! Perplexity Agent API client (`POST /v1/agent`, typed SSE events).
//!
//! `AgentModel.stream` reports text, sources and the final state synchronously
//! through a sink. `asLanguageModel` maps the same events to the SDK's V3
//! interface, so existing SDK code gets streaming and `source` parts.
//! Slices passed to a sink are only valid during that call.
const std = @import("std");
const sdk = @import("provider");
const utils = @import("provider-utils");
const lm = sdk.language_model;
const Http = utils.HttpClient;

pub const Settings = struct {
    base_url: []const u8 = "https://api.perplexity.ai",
    /// Falls back to PERPLEXITY_API_KEY.
    api_key: ?[]const u8 = null,
    http_client: ?Http = null,
    /// Ask for web search when a model is addressed directly; presets already
    /// carry their own tools.
    web_search: bool = true,
};

pub const Source = struct {
    /// Number the answer uses to cite this source; null when the API gave none.
    id: ?i64 = null,
    title: []const u8 = "",
    url: []const u8,
    snippet: []const u8 = "",
};

pub const Finish = struct {
    reason: lm.LanguageModelV3FinishReason = .unknown,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
};

pub const Event = union(enum) {
    text: []const u8,
    source: Source,
    /// The last source of one batch was delivered.
    sources_end,
};

pub const Sink = struct {
    ctx: *anyopaque,
    on_event: *const fn (*anyopaque, Event) anyerror!void,
};

const presets = [_][]const u8{ "fast", "low", "medium", "high", "xhigh" };
const max_event_bytes = 16 * 1024 * 1024;

pub const AgentModel = struct {
    allocator: std.mem.Allocator,
    model_id: []const u8,
    settings: Settings = .{},

    const Self = @This();

    /// Returns only after the response reached a terminal event. A stream that
    /// stops early is an error, never a short answer.
    pub fn stream(self: *Self, options: lm.LanguageModelV3CallOptions, sink: Sink) !Finish {
        if (options.error_diagnostic) |d| d.* = .{ .provider = "perplexity.agent" };
        const client = self.settings.http_client orelse return error.NoHttpClient;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var headers: std.ArrayList(Http.Header) = .empty;
        try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });
        try headers.append(arena, .{ .name = "Accept", .value = "text/event-stream" });
        if (self.settings.api_key orelse sdk.getenv("PERPLEXITY_API_KEY")) |key| {
            try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) });
        }
        if (options.headers) |extra| {
            var it = extra.iterator();
            while (it.next()) |e| {
                for (headers.items) |*h| {
                    if (std.ascii.eqlIgnoreCase(h.name, e.key_ptr.*)) {
                        h.value = e.value_ptr.*;
                        break;
                    }
                } else try headers.append(arena, .{ .name = e.key_ptr.*, .value = e.value_ptr.* });
            }
        }

        var state: State = .{
            .gpa = self.allocator,
            .sink = sink,
            .diag = options.error_diagnostic,
            .parser = utils.EventSourceParser.initWithMaxBuffer(self.allocator, max_event_bytes),
            .seen = std.StringHashMap(std.ArrayList(u8)).init(arena),
            .arena = arena,
        };
        defer state.parser.deinit();
        client.requestStreaming(.{
            .method = .POST,
            .url = try std.fmt.allocPrint(arena, "{s}/v1/agent", .{std.mem.trimEnd(u8, self.settings.base_url, "/")}),
            .headers = headers.items,
            .body = try self.requestBody(arena, options),
        }, arena, .{
            .on_headers = State.onHeaders,
            .on_chunk = State.onChunk,
            .on_complete = State.onComplete,
            .on_error = State.onError,
            .ctx = &state,
        });
        if (state.failure) |err| return err;
        return state.finish orelse state.fail(error.IncompleteStream, "The answer stream ended before the response was complete");
    }

    fn requestBody(self: *Self, arena: std.mem.Allocator, options: lm.LanguageModelV3CallOptions) ![]const u8 {
        const Message = struct { type: []const u8 = "message", role: []const u8, content: []const u8 };
        const Tool = struct { type: []const u8 };
        if (std.mem.startsWith(u8, self.model_id, "sonar") or std.mem.startsWith(u8, self.model_id, "llama-3.1-sonar")) {
            if (options.error_diagnostic) |d| {
                d.kind = .invalid_request;
                d.setMessage("Sonar chat model ids do not exist on the Agent API; use fast, low, medium, high, xhigh or a full id such as perplexity/sonar");
            }
            return error.LegacyModelId;
        }
        if (options.tools != null) return error.UnsupportedTools;

        var messages: std.ArrayList(Message) = .empty;
        for (options.prompt) |msg| {
            var text: std.ArrayList(u8) = .empty;
            switch (msg.content) {
                .system => |s| try text.appendSlice(arena, s),
                .user => |parts| for (parts) |p| switch (p) {
                    .text => |t| try text.appendSlice(arena, t.text),
                    else => return error.UnsupportedPromptPart,
                },
                .assistant => |parts| for (parts) |p| switch (p) {
                    .text => |t| try text.appendSlice(arena, t.text),
                    else => return error.UnsupportedPromptPart,
                },
                .tool => return error.UnsupportedPromptPart,
            }
            try messages.append(arena, .{ .role = msg.role.toString(), .content = text.items });
        }
        const is_preset = for (presets) |p| {
            if (std.mem.eql(u8, p, self.model_id)) break true;
        } else false;
        return std.json.Stringify.valueAlloc(arena, .{
            .preset = if (is_preset) self.model_id else null,
            .model = if (is_preset) null else self.model_id,
            .input = messages.items,
            .stream = true,
            .max_output_tokens = options.max_output_tokens,
            .temperature = options.temperature,
            .top_p = options.top_p,
            .tools = if (!is_preset and self.settings.web_search) @as(?[]const Tool, &.{.{ .type = "web_search" }}) else null,
        }, .{ .emit_null_optional_fields = false });
    }

    pub fn asLanguageModel(self: *Self) lm.LanguageModelV3 {
        return .{ .impl = self, .vtable = &vtable };
    }

    const vtable = lm.LanguageModelV3.VTable{
        .getProvider = struct {
            fn f(_: *anyopaque) []const u8 {
                return "perplexity.agent";
            }
        }.f,
        .getModelId = struct {
            fn f(p: *anyopaque) []const u8 {
                const self: *Self = @ptrCast(@alignCast(p));
                return self.model_id;
            }
        }.f,
        .getSupportedUrls = struct {
            fn f(_: *anyopaque, a: std.mem.Allocator, cb: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void, ctx: ?*anyopaque) void {
                cb(ctx, .{ .success = std.StringHashMap([]const []const u8).init(a) });
            }
        }.f,
        .doGenerate = generate,
        .doStream = streamParts,
    };

    /// Collects the stream: one text part followed by its sources.
    fn generate(p: *anyopaque, options: lm.LanguageModelV3CallOptions, a: std.mem.Allocator, cb: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void, ctx: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(p));
        const Collect = struct {
            a: std.mem.Allocator,
            text: std.ArrayList(u8) = .empty,
            parts: std.ArrayList(lm.LanguageModelV3Content) = .empty,

            fn on(c: *anyopaque, event: Event) anyerror!void {
                const s: *@This() = @ptrCast(@alignCast(c));
                switch (event) {
                    .text => |t| try s.text.appendSlice(s.a, t),
                    .source => |src| {
                        var buf: [24]u8 = undefined;
                        try s.parts.ensureUnusedCapacity(s.a, 1);
                        // LanguageModelV3Source.clone does not compile at this SDK revision.
                        const v = v3Source(src, &buf);
                        const id = try s.a.dupe(u8, v.id);
                        errdefer s.a.free(id);
                        const url = try s.a.dupe(u8, src.url);
                        errdefer s.a.free(url);
                        const title = if (src.title.len > 0) try s.a.dupe(u8, src.title) else null;
                        s.parts.appendAssumeCapacity(.{ .source = lm.LanguageModelV3Source.initUrl(id, url, title) });
                    },
                    .sources_end => {},
                }
            }

            fn run(s: *@This(), model: *Self, o: lm.LanguageModelV3CallOptions) !lm.LanguageModelV3.GenerateSuccess {
                errdefer {
                    s.text.deinit(s.a);
                    for (s.parts.items) |*part| part.deinit(s.a);
                    s.parts.deinit(s.a);
                }
                const finish = try model.stream(o, .{ .ctx = s, .on_event = on });
                try s.parts.ensureUnusedCapacity(s.a, 1);
                const text = try s.text.toOwnedSlice(s.a);
                s.parts.insertAssumeCapacity(0, .{ .text = .{ .text = text } });
                return .{
                    .content = try s.parts.toOwnedSlice(s.a),
                    .finish_reason = finish.reason,
                    .usage = lm.LanguageModelV3Usage.initWithTotals(finish.input_tokens, finish.output_tokens),
                };
            }
        };
        var collect: Collect = .{ .a = a };
        cb(ctx, if (collect.run(self, options)) |ok| .{ .success = ok } else |err| .{ .failure = err });
    }

    fn streamParts(p: *anyopaque, options: lm.LanguageModelV3CallOptions, _: std.mem.Allocator, cbs: lm.LanguageModelV3.StreamCallbacks) void {
        const self: *Self = @ptrCast(@alignCast(p));
        const Forward = struct {
            cbs: lm.LanguageModelV3.StreamCallbacks,
            started: bool = false,

            fn on(c: *anyopaque, event: Event) anyerror!void {
                const s: *@This() = @ptrCast(@alignCast(c));
                switch (event) {
                    .text => |t| {
                        if (!s.started) s.cbs.on_part(s.cbs.ctx, .{ .text_start = .{ .id = "0" } });
                        s.started = true;
                        s.cbs.on_part(s.cbs.ctx, .{ .text_delta = .{ .id = "0", .delta = t } });
                    },
                    .source => |src| {
                        var buf: [24]u8 = undefined;
                        s.cbs.on_part(s.cbs.ctx, .{ .source = v3Source(src, &buf) });
                    },
                    .sources_end => {},
                }
            }
        };
        var forward: Forward = .{ .cbs = cbs };
        const finish = self.stream(options, .{ .ctx = &forward, .on_event = Forward.on }) catch |err| {
            cbs.on_error(cbs.ctx, err);
            return;
        };
        if (forward.started) cbs.on_part(cbs.ctx, .{ .text_end = .{ .id = "0" } });
        cbs.on_part(cbs.ctx, .{ .finish = .{
            .finish_reason = finish.reason,
            .usage = lm.LanguageModelV3Usage.initWithTotals(finish.input_tokens, finish.output_tokens),
        } });
        cbs.on_complete(cbs.ctx, null);
    }
};

fn v3Source(s: Source, buf: []u8) lm.LanguageModelV3Source {
    const id = if (s.id) |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch "" else s.url;
    return lm.LanguageModelV3Source.initUrl(id, s.url, if (s.title.len > 0) s.title else null);
}

const Result = struct { id: ?i64 = null, title: ?[]const u8 = null, url: []const u8, snippet: ?[]const u8 = null };
const Part = struct { type: []const u8, text: ?[]const u8 = null };
const Item = struct {
    type: []const u8,
    id: ?[]const u8 = null,
    content: ?std.json.Value = null,
    results: ?std.json.Value = null,
    contents: ?std.json.Value = null,
};
const Usage = struct { input_tokens: ?u64 = null, output_tokens: ?u64 = null };
const ResponseBody = struct {
    status: []const u8 = "",
    output: ?[]const Item = null,
    usage: ?Usage = null,
    incomplete_details: ?struct { reason: []const u8 = "" } = null,
};
const Wire = struct {
    type: []const u8,
    item_id: ?[]const u8 = null,
    content_index: ?u64 = null,
    delta: ?[]const u8 = null,
    text: ?[]const u8 = null,
    results: ?[]const Result = null,
    contents: ?[]const Result = null,
    item: ?Item = null,
    response: ?ResponseBody = null,
    @"error": ?struct { message: []const u8 = "", code: ?[]const u8 = null } = null,
};

const State = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    sink: Sink,
    diag: ?*sdk.ErrorDiagnostic,
    parser: utils.EventSourceParser,
    /// Text already delivered per message part, to recover text the deltas
    /// missed without repeating any.
    seen: std.StringHashMap(std.ArrayList(u8)),
    known: std.AutoHashMapUnmanaged(u64, void) = .empty,
    status: u16 = 200,
    error_body: std.ArrayList(u8) = .empty,
    failure: ?anyerror = null,
    finish: ?Finish = null,

    fn from(ctx: ?*anyopaque) *State {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn fail(self: *State, err: anyerror, message: []const u8) anyerror {
        if (self.diag) |d| {
            if (d.kind == .none) d.kind = if (err == error.IncompleteStream) .network else .api_call;
            d.setMessage(message);
        }
        if (self.failure == null) self.failure = err;
        return err;
    }

    fn onHeaders(ctx: ?*anyopaque, status: u16, _: []const Http.Header) void {
        from(ctx).status = status;
    }

    fn onChunk(ctx: ?*anyopaque, chunk: []const u8) void {
        const self = from(ctx);
        if (self.failure != null or self.finish != null) return;
        if (self.status < 200 or self.status > 299) {
            const room = sdk.ErrorDiagnostic.response_body_capacity -| self.error_body.items.len;
            self.error_body.appendSlice(self.arena, chunk[0..@min(room, chunk.len)]) catch {};
            return;
        }
        self.parser.feed(chunk, onSse, self) catch |err| {
            self.failure = self.failure orelse err;
        };
    }

    fn onComplete(ctx: ?*anyopaque) void {
        const self = from(ctx);
        if (self.status >= 200 and self.status <= 299) return;
        if (self.diag) |d| d.populateFromResponse(self.status, self.error_body.items);
        self.failure = error.ApiCallError;
    }

    fn onError(ctx: ?*anyopaque, err: Http.HttpError) void {
        const self = from(ctx);
        // The answer is already whole; a late transport error changes nothing.
        if (self.finish != null or self.failure != null) return;
        if (self.diag) |d| {
            d.kind = if (err.kind == .timeout) .timeout else .network;
            d.is_retryable = err.isRetryable();
            d.setMessage(err.message);
        }
        self.failure = error.ApiCallError;
    }

    fn onSse(ctx: ?*anyopaque, event: utils.EventSourceParser.Event) void {
        const self = from(ctx);
        if (self.failure != null or self.finish != null) return;
        self.handle(event.data) catch |err| {
            self.failure = self.failure orelse err;
        };
    }

    fn handle(self: *State, data: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const ev = std.json.parseFromSliceLeaky(Wire, a, data, .{ .ignore_unknown_fields = true }) catch
            return self.fail(error.InvalidResponse, "The server sent an event that is not valid Agent API JSON");
        const is = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (is(ev.type, "response.output_text.delta")) {
            if (ev.delta) |d| try self.text(ev.item_id, ev.content_index orelse 0, d, false);
        } else if (is(ev.type, "response.output_text.done")) {
            if (ev.text) |t| try self.text(ev.item_id, ev.content_index orelse 0, t, true);
        } else if (is(ev.type, "response.reasoning.search_results")) {
            try self.sources(ev.results orelse &.{});
        } else if (is(ev.type, "response.reasoning.fetch_url_results")) {
            try self.sources(ev.contents orelse &.{});
        } else if (is(ev.type, "response.output_item.done")) {
            if (ev.item) |i| try self.outputItem(a, i);
        } else if (is(ev.type, "response.completed") or is(ev.type, "response.incomplete")) {
            const r = ev.response orelse ResponseBody{};
            for (r.output orelse &.{}) |i| try self.outputItem(a, i);
            const usage = r.usage orelse Usage{};
            const cut = is(ev.type, "response.incomplete") or is(r.status, "incomplete");
            self.finish = .{
                .reason = if (!cut) .stop else if (r.incomplete_details) |d| (if (is(d.reason, "content_filter")) .content_filter else .length) else .length,
                .input_tokens = usage.input_tokens,
                .output_tokens = usage.output_tokens,
            };
        } else if (is(ev.type, "response.failed") or is(ev.type, "error")) {
            return self.fail(error.ApiCallError, if (ev.@"error") |e| e.message else "The provider reported a failed response");
        }
        // Other event types are progress information.
    }

    fn outputItem(self: *State, a: std.mem.Allocator, item: Item) !void {
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        if (std.mem.eql(u8, item.type, "message")) {
            const parts = try std.json.parseFromValueLeaky([]const Part, a, item.content orelse return, opts);
            for (parts, 0..) |part, i| {
                if (std.mem.eql(u8, part.type, "output_text")) if (part.text) |t| try self.text(item.id, i, t, true);
            }
        } else if (std.mem.eql(u8, item.type, "search_results")) {
            if (item.results) |v| if (v != .null) try self.sources(try std.json.parseFromValueLeaky([]const Result, a, v, opts));
        } else if (std.mem.eql(u8, item.type, "fetch_url_results")) {
            if (item.contents) |v| if (v != .null) try self.sources(try std.json.parseFromValueLeaky([]const Result, a, v, opts));
        }
    }

    fn sources(self: *State, results: []const Result) !void {
        var fresh = false;
        for (results) |r| {
            const source: Source = .{ .id = r.id, .title = r.title orelse "", .url = r.url, .snippet = r.snippet orelse "" };
            // The same result is repeated in progress, item and final events.
            var hash = std.hash.Wyhash.init(@bitCast(source.id orelse -1));
            hash.update(source.url);
            hash.update("\n");
            hash.update(source.snippet);
            if ((try self.known.getOrPut(self.arena, hash.final())).found_existing) continue;
            fresh = true;
            try self.sink.on_event(self.sink.ctx, .{ .source = source });
        }
        if (fresh) try self.sink.on_event(self.sink.ctx, .sources_end);
    }

    fn text(self: *State, item_id: ?[]const u8, index: u64, value: []const u8, whole: bool) !void {
        const key = try std.fmt.allocPrint(self.gpa, "{s}/{d}", .{ item_id orelse "", index });
        defer self.gpa.free(key);
        const slot = try self.seen.getOrPut(key);
        if (!slot.found_existing) {
            slot.key_ptr.* = try self.arena.dupe(u8, key);
            slot.value_ptr.* = .empty;
        }
        var fresh = value;
        if (whole) {
            if (!std.mem.startsWith(u8, value, slot.value_ptr.items)) return;
            fresh = value[slot.value_ptr.items.len..];
        }
        if (fresh.len == 0) return;
        try slot.value_ptr.appendSlice(self.arena, fresh);
        try self.sink.on_event(self.sink.ctx, .{ .text = fresh });
    }
};
