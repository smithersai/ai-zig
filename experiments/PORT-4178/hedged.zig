//! Hedged streaming for Hugging Face Inference Providers.
//!
//! One logical answer, several interchangeable routes ("model:provider"). An
//! attempt starts on the first route. If it fails, or stays silent for
//! `hedge_after_ms`, the next route starts while the first keeps running. The
//! first attempt to produce a token is committed and the others are canceled.
//!
//! If the committed stream dies, a fresh attempt regenerates the answer and is
//! compared byte for byte with what the caller already received. Only text
//! past a complete match is delivered. A different answer is rejected, so two
//! different generations are never spliced together.
//!
//! All callbacks run on the thread that called `doStream`.
const std = @import("std");
const provider = @import("provider");
const HttpClient = @import("provider-utils").HttpClient;
const HuggingFaceProvider = @import("huggingface").HuggingFaceProvider;
const Decoder = @import("decoder.zig").Decoder;
const Channel = @import("decoder.zig").Channel;
const lm = provider.language_model;
const Io = std.Io;

pub const Settings = struct {
    /// e.g. "https://router.huggingface.co/v1" or a dedicated endpoint.
    base_url: []const u8,
    /// Falls back to HUGGINGFACE_API_KEY, as the existing provider does.
    api_key: ?[]const u8 = null,
    /// Model IDs that answer the same request, in order of preference.
    routes: []const []const u8,
    /// null disables hedging and leaves sequential failover.
    hedge_after_ms: ?u32 = 400,
    /// Upper bound on requests per call, including hedges and retries.
    max_attempts: u8 = 4,
    /// Wait before asking a route that this call has already used.
    retry_delay_ms: u32 = 250,
    first_token_timeout_ms: u32 = 60_000,
    /// Longest silence tolerated once an answer has started.
    stall_timeout_ms: u32 = 15_000,
    /// Regenerate and verify after a mid-answer failure.
    takeover: bool = true,
};

/// What a call cost. Pass a pointer in `HedgedChatModel.report` to receive it.
pub const Report = struct {
    attempts: u8 = 0,
    takeovers: u8 = 0,
    route: ?[]const u8 = null,
};

pub const HedgedChatModel = struct {
    /// Must be thread-safe.
    gpa: std.mem.Allocator,
    io: Io,
    settings: Settings,
    /// Shared by all calls, so connections are reused.
    client: std.http.Client,
    report: ?*Report = null,

    /// `io` must support concurrency, like the one in `std.process.Init`.
    pub fn init(gpa: std.mem.Allocator, io: Io, settings: Settings) error{InvalidArgument}!HedgedChatModel {
        if (settings.routes.len == 0 or settings.routes.len > max_attempts_limit or
            settings.max_attempts == 0 or settings.max_attempts > max_attempts_limit) return error.InvalidArgument;
        return .{ .gpa = gpa, .io = io, .settings = settings, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *HedgedChatModel) void {
        self.client.deinit();
    }

    pub fn asLanguageModel(self: *HedgedChatModel) lm.LanguageModelV3 {
        return lm.asLanguageModel(HedgedChatModel, self);
    }

    pub fn getProvider(_: *const HedgedChatModel) []const u8 {
        return "huggingface.hedged";
    }

    pub fn getModelId(self: *const HedgedChatModel) []const u8 {
        return self.settings.routes[0];
    }

    pub fn getSupportedUrls(
        _: *const HedgedChatModel,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.SupportedUrlsResult) void,
        ctx: ?*anyopaque,
    ) void {
        callback(ctx, .{ .success = std.StringHashMap([]const []const u8).init(allocator) });
    }

    pub fn doStream(
        self: *HedgedChatModel,
        options: lm.LanguageModelV3CallOptions,
        _: std.mem.Allocator,
        callbacks: lm.LanguageModelV3.StreamCallbacks,
    ) void {
        var session: Session = .{ .model = self, .options = options, .callbacks = callbacks };
        defer session.deinit();
        session.drive() catch |err| {
            callbacks.on_error(callbacks.ctx, err);
            return;
        };
        callbacks.on_complete(callbacks.ctx, null);
        session.drainWinner();
    }

    pub fn doGenerate(
        self: *HedgedChatModel,
        options: lm.LanguageModelV3CallOptions,
        allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, lm.LanguageModelV3.GenerateResult) void,
        ctx: ?*anyopaque,
    ) void {
        var collector: Collector = .{ .allocator = allocator };
        self.doStream(options, allocator, .{
            .on_part = Collector.onPart,
            .on_error = Collector.onError,
            .on_complete = Collector.onComplete,
            .ctx = &collector,
        });
        callback(ctx, if (collector.finish()) |result| .{ .success = result } else |err| .{ .failure = err });
    }
};

pub const max_attempts_limit = 16;
const never = std.math.maxInt(i96);

const Lane = struct {
    session: *Session,
    route: []const u8,
    route_index: u8,
    arena: std.heap.ArenaAllocator,
    request: Captured,
    decoder: Decoder,
    future: ?Io.Future(void) = null,
    live: bool = true,
    launched: i96,
    activity: i96,
    /// How much already delivered output this lane has reproduced, per channel.
    verified: [2]usize = .{ 0, 0 },
    /// Bytes read but not yet decoded. Guarded by `Session.mutex`.
    pending: usize = 0,

    const high_water = 256 * 1024;

    fn run(lane: *Lane) void {
        var end: End = .{};
        lane.transfer(&end) catch |err| {
            end.err = err;
        };
        lane.session.post(.{ .lane = lane, .body = .{ .end = end } }) catch {
            const s = lane.session;
            s.mutex.lockUncancelable(s.model.io);
            defer s.mutex.unlock(s.model.io);
            s.out_of_memory = true;
            s.arrived.signal(s.model.io);
        };
    }

    fn transfer(lane: *Lane, end: *End) !void {
        lane.exchange(end) catch |err| switch (err) {
            // A pooled connection may have been closed while idle. Nothing was
            // answered, so open another one.
            error.HttpConnectionClosing => return lane.exchange(end),
            else => return err,
        };
    }

    fn exchange(lane: *Lane, end: *End) !void {
        const s = lane.session;
        const uri = try std.Uri.parse(lane.request.url);
        var req = try s.model.client.request(.POST, uri, .{
            .extra_headers = lane.request.extra_headers,
            .headers = .{
                .authorization = if (lane.request.authorization) |v| .{ .override = v } else .omit,
                .content_type = .{ .override = "application/json" },
                // Compression would make a proxy hold tokens back.
                .accept_encoding = .{ .override = "identity" },
            },
            // Never forward the token to another host.
            .redirect_behavior = .unhandled,
        });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = lane.request.body.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(lane.request.body);
        try body.end();
        try req.connection.?.flush();

        var response = try req.receiveHead(&.{});
        end.status = @backingInt(response.head.status);
        var buffer: [8192]u8 = undefined;
        const reader = response.reader(&buffer);
        if (end.status != 200) {
            var w: Io.Writer = .fixed(&end.excerpt);
            _ = reader.streamRemaining(&w) catch {};
            end.excerpt_len = w.end;
            return error.ApiCallError;
        }
        while (true) {
            const bytes = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            const copy = try s.model.gpa.dupe(u8, bytes);
            reader.toss(bytes.len);
            s.post(.{ .lane = lane, .body = .{ .bytes = copy } }) catch |err| {
                s.model.gpa.free(copy);
                return err;
            };
            try s.waitForSpace(lane);
        }
    }

    fn deadline(lane: *const Lane, winner: ?*Lane) i96 {
        const cfg = &lane.session.model.settings;
        // A lane that is still catching up has started answering too.
        const answering = winner == lane or lane.verified[0] + lane.verified[1] > 0;
        return if (answering)
            lane.activity + ms(cfg.stall_timeout_ms)
        else
            lane.launched + ms(cfg.first_token_timeout_ms);
    }
};

const End = struct {
    err: ?anyerror = null,
    status: u16 = 0,
    excerpt: [2048]u8 = undefined,
    excerpt_len: usize = 0,
};

const Message = struct {
    lane: *Lane,
    body: union(enum) { bytes: []u8, end: End },
};

const Session = struct {
    model: *HedgedChatModel,
    options: lm.LanguageModelV3CallOptions,
    callbacks: lm.LanguageModelV3.StreamCallbacks,

    // Shared with lane tasks.
    mutex: Io.Mutex = .init,
    arrived: Io.Condition = .init,
    space: Io.Condition = .init,
    inbox: std.ArrayList(Message) = .empty,
    out_of_memory: bool = false,

    // Used by the calling thread only.
    lanes: std.ArrayList(*Lane) = .empty,
    batch: std.ArrayList(Message) = .empty,
    batch_next: usize = 0,
    winner: ?*Lane = null,
    next_launch: i96 = 0,
    route_cursor: usize = 0,
    rejected_routes: u16 = 0,
    delivered: [2]std.ArrayList(u8) = .{ .empty, .empty },
    started: bool = false,
    open: ?Channel = null,
    blocks: u32 = 0,
    block_id: [12]u8 = undefined,
    block_id_len: usize = 0,
    takeovers: u8 = 0,
    last_error: anyerror = error.NoResponse,

    fn deinit(s: *Session) void {
        const gpa = s.model.gpa;
        if (s.model.report) |r| r.* = .{
            .attempts = @intCast(s.lanes.items.len),
            .takeovers = s.takeovers,
            .route = if (s.winner) |w| w.route else null,
        };
        for (s.lanes.items) |lane| s.stop(lane);
        for (s.inbox.items) |m| if (m.body == .bytes) gpa.free(m.body.bytes);
        for (s.batch.items[s.batch_next..]) |m| if (m.body == .bytes) gpa.free(m.body.bytes);
        s.inbox.deinit(gpa);
        s.batch.deinit(gpa);
        for (s.lanes.items) |lane| {
            lane.decoder.deinit();
            lane.arena.deinit();
            gpa.destroy(lane);
        }
        s.lanes.deinit(gpa);
        for (&s.delivered) |*d| d.deinit(gpa);
    }

    fn drive(s: *Session) !void {
        const cfg = &s.model.settings;
        if (s.options.error_diagnostic) |d| d.* = .{ .provider = "huggingface.hedged" };
        while (true) {
            const can_launch = s.winner == null and s.lanes.items.len < cfg.max_attempts;
            if (can_launch and s.now() >= s.next_launch) {
                try s.launch();
                continue;
            }
            var wake: i96 = if (can_launch) s.next_launch else never;
            var any_live = false;
            for (s.lanes.items) |lane| if (lane.live) {
                any_live = true;
                wake = @min(wake, lane.deadline(s.winner));
            };
            if (!any_live and !can_launch) return s.last_error;

            const message = s.receive(wake) catch |err| switch (err) {
                error.Timeout => {
                    const at = s.now();
                    for (s.lanes.items) |lane| if (lane.live and at >= lane.deadline(s.winner)) {
                        const reason: anyerror = if (s.winner == lane or lane.verified[0] + lane.verified[1] > 0) error.StreamStalled else error.Timeout;
                        try s.failLane(lane, .{ .err = reason });
                    };
                    continue;
                },
                else => return err,
            };
            const lane = message.lane;
            switch (message.body) {
                .bytes => |bytes| {
                    defer s.model.gpa.free(bytes);
                    s.release(lane, bytes.len);
                    if (!lane.live) continue;
                    lane.activity = s.now();
                    lane.decoder.feed(bytes, Sink{ .s = s, .lane = lane }) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {
                            try s.failLane(lane, .{ .err = err });
                            continue;
                        },
                    };
                    if (lane.decoder.done and try s.complete(lane)) return;
                },
                .end => |end| {
                    if (!lane.live) continue;
                    if (end.err == null and try s.complete(lane)) return;
                    if (lane.live) try s.failLane(lane, end);
                },
            }
        }
    }

    fn launch(s: *Session) !void {
        const cfg = &s.model.settings;
        const gpa = s.model.gpa;
        const route_index: u8 = for (0..cfg.routes.len) |step| {
            const i = (s.route_cursor + step) % cfg.routes.len;
            if (s.rejected_routes & (@as(u16, 1) << @intCast(i)) == 0) break @intCast(i);
        } else return s.last_error;
        s.route_cursor = route_index + 1;

        const lane = try gpa.create(Lane);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const request = captureRequest(arena.allocator(), cfg, cfg.routes[route_index], s.options) catch |err| {
            arena.deinit();
            gpa.destroy(lane);
            return err;
        };
        const at = s.now();
        lane.* = .{
            .session = s,
            .route = cfg.routes[route_index],
            .route_index = route_index,
            .arena = arena,
            .request = request,
            .decoder = .init(gpa),
            .launched = at,
            .activity = at,
        };
        s.lanes.append(gpa, lane) catch |err| {
            lane.arena.deinit();
            gpa.destroy(lane);
            return err;
        };
        s.next_launch = if (cfg.hedge_after_ms) |delay| at + ms(delay) else never;
        lane.future = try s.model.io.concurrent(Lane.run, .{lane});
    }

    /// Returns true when the answer was delivered in full.
    fn complete(s: *Session, lane: *Lane) !bool {
        const reason = lane.decoder.finish_reason orelse {
            try s.failLane(lane, .{ .err = error.StreamTruncated });
            return false;
        };
        // A shorter answer than the one already delivered is a different answer.
        for (lane.verified, s.delivered) |n, d| if (n != d.items.len) {
            try s.failLane(lane, .{ .err = error.StreamDiverged });
            return false;
        };
        s.commit(lane);
        s.closeBlock();
        for (lane.decoder.tools.items) |*tool| {
            if (tool.name.len == 0) continue;
            const args = tool.arguments.items;
            s.emit(.{ .tool_input_start = .{ .id = tool.id, .tool_name = tool.name } });
            s.emit(.{ .tool_input_delta = .{ .id = tool.id, .delta = args } });
            s.emit(.{ .tool_input_end = .{ .id = tool.id } });
            s.emit(.{ .tool_call = .{ .tool_call_id = tool.id, .tool_name = tool.name, .input = args } });
        }
        s.emit(.{ .finish = .{ .usage = lane.decoder.usage, .finish_reason = reason } });
        s.cancelLosers();
        return true;
    }

    fn failLane(s: *Session, lane: *Lane, end: End) !void {
        const err = end.err orelse error.StreamTruncated;
        s.stop(lane);
        s.last_error = err;
        if (s.options.error_diagnostic) |d| {
            if (end.status >= 400) {
                d.populateFromResponse(end.status, end.excerpt[0..end.excerpt_len]);
            } else {
                d.kind = if (err == error.Timeout or err == error.StreamStalled) .timeout else .network;
                d.is_retryable = true;
                d.setMessage(@errorName(err));
            }
        }
        switch (end.status) {
            // Every route shares the token.
            401, 403 => return err,
            408, 409, 425, 429 => {},
            400, 402, 404...407, 410...424, 426...428, 430...499 => {
                s.rejected_routes |= @as(u16, 1) << @intCast(lane.route_index);
            },
            else => {},
        }
        if (s.winner == lane) {
            if (!s.model.settings.takeover) return err;
            s.winner = null;
            s.takeovers += 1;
        }
        const revisit = s.lanes.items.len >= s.model.settings.routes.len;
        const delay: i96 = if (revisit) ms(s.model.settings.retry_delay_ms) else 0;
        s.next_launch = @min(s.next_launch, s.now() + delay);
    }

    fn commit(s: *Session, lane: *Lane) void {
        s.winner = lane;
        if (s.started) return;
        s.started = true;
        s.emit(.{ .stream_start = .{ .warnings = &.{} } });
        s.emit(.{ .response_metadata = .{ .id = lane.decoder.id, .model_id = lane.decoder.model } });
    }

    fn cancelLosers(s: *Session) void {
        for (s.lanes.items) |other| if (other != s.winner and other.live) s.stop(other);
    }

    /// Cancels the task and waits for it to let go of its connection.
    fn stop(s: *Session, lane: *Lane) void {
        lane.live = false;
        if (lane.future) |*future| future.cancel(s.model.io);
        lane.future = null;
    }

    /// Lets the final bytes arrive, so the connection returns to the pool.
    fn drainWinner(s: *Session) void {
        const winner = s.winner orelse return;
        const until = s.now() + ms(50);
        while (true) {
            const message = s.receive(until) catch return;
            switch (message.body) {
                .bytes => |bytes| {
                    s.release(message.lane, bytes.len);
                    s.model.gpa.free(bytes);
                },
                .end => if (message.lane == winner) return,
            }
        }
    }

    const Sink = struct {
        s: *Session,
        lane: *Lane,

        pub fn onText(sink: Sink, channel: Channel, slice: []const u8) !void {
            const s = sink.s;
            const delivered = &s.delivered[@backingInt(channel)];
            const verified = &sink.lane.verified[@backingInt(channel)];
            const known = delivered.items[verified.*..];
            const overlap = @min(known.len, slice.len);
            if (!std.mem.eql(u8, known[0..overlap], slice[0..overlap])) return error.StreamDiverged;
            verified.* += overlap;
            const fresh = slice[overlap..];
            if (fresh.len == 0) {
                // Catching up is progress, so do not hedge against it yet.
                if (s.winner == null) if (s.model.settings.hedge_after_ms) |delay| {
                    s.next_launch = @max(s.next_launch, s.now() + ms(delay));
                };
                return;
            }
            // Text after reasoning that is only partly reproduced is not a continuation.
            if (channel == .text and sink.lane.verified[0] != s.delivered[0].items.len) return error.StreamDiverged;
            try delivered.appendSlice(s.model.gpa, fresh);
            verified.* = delivered.items.len;
            const first = s.winner != sink.lane;
            s.commit(sink.lane);
            s.openBlock(channel);
            const id = s.block_id[0..s.block_id_len];
            s.emit(switch (channel) {
                .text => .{ .text_delta = .{ .id = id, .delta = fresh } },
                .reasoning => .{ .reasoning_delta = .{ .id = id, .delta = fresh } },
            });
            // The caller has the token before we spend time on the losers.
            if (first) s.cancelLosers();
        }

        pub fn onTool(sink: Sink) !void {
            const s = sink.s;
            if (s.winner == sink.lane) return;
            for (sink.lane.verified, s.delivered) |n, d| if (n != d.items.len) return error.StreamDiverged;
            s.commit(sink.lane);
            s.cancelLosers();
        }
    };

    fn openBlock(s: *Session, channel: Channel) void {
        if (s.open == channel) return;
        s.closeBlock();
        s.open = channel;
        s.block_id_len = (std.fmt.bufPrint(&s.block_id, "{d}", .{s.blocks}) catch unreachable).len;
        s.blocks += 1;
        const id = s.block_id[0..s.block_id_len];
        s.emit(switch (channel) {
            .text => .{ .text_start = .{ .id = id } },
            .reasoning => .{ .reasoning_start = .{ .id = id } },
        });
    }

    fn closeBlock(s: *Session) void {
        const id = s.block_id[0..s.block_id_len];
        s.emit(switch (s.open orelse return) {
            .text => .{ .text_end = .{ .id = id } },
            .reasoning => .{ .reasoning_end = .{ .id = id } },
        });
        s.open = null;
    }

    fn emit(s: *Session, part: lm.LanguageModelV3StreamPart) void {
        s.callbacks.on_part(s.callbacks.ctx, part);
    }

    fn now(s: *Session) i96 {
        return Io.Clock.awake.now(s.model.io).nanoseconds;
    }

    fn post(s: *Session, message: Message) !void {
        const io = s.model.io;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        try s.inbox.append(s.model.gpa, message);
        if (message.body == .bytes) message.lane.pending += message.body.bytes.len;
        s.arrived.signal(io);
    }

    fn waitForSpace(s: *Session, lane: *Lane) !void {
        const io = s.model.io;
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        while (lane.pending > Lane.high_water) try s.space.wait(io, &s.mutex);
    }

    fn release(s: *Session, lane: *Lane, n: usize) void {
        const io = s.model.io;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        lane.pending -= n;
        s.space.broadcast(io);
    }

    fn receive(s: *Session, deadline: i96) !Message {
        if (s.batch_next == s.batch.items.len) {
            const io = s.model.io;
            s.batch.clearRetainingCapacity();
            s.batch_next = 0;
            try s.mutex.lock(io);
            defer s.mutex.unlock(io);
            while (s.inbox.items.len == 0) {
                if (s.out_of_memory) return error.OutOfMemory;
                try s.arrived.waitTimeout(io, &s.mutex, if (deadline == never) .none else .{
                    .deadline = .{ .raw = .{ .nanoseconds = deadline }, .clock = .awake },
                });
            }
            std.mem.swap(std.ArrayList(Message), &s.inbox, &s.batch);
        }
        defer s.batch_next += 1;
        return s.batch.items[s.batch_next];
    }
};

fn ms(n: u32) i96 {
    return @as(i96, n) * std.time.ns_per_ms;
}

const Captured = struct {
    url: []const u8,
    body: []const u8,
    authorization: ?[]const u8,
    extra_headers: []const std.http.Header,
};

/// Builds the request with the shipped provider and keeps it instead of
/// sending it, so prompts, tools and settings are encoded exactly as today.
fn captureRequest(
    arena: std.mem.Allocator,
    cfg: *const Settings,
    route: []const u8,
    options: lm.LanguageModelV3CallOptions,
) !Captured {
    const Capture = struct {
        arena: std.mem.Allocator,
        result: anyerror!Captured = error.NoRequest,
        failure: anyerror = error.NoRequest,

        const vtable: HttpClient.VTable = .{ .request = request, .requestStreaming = undefined, .cancel = null };

        fn request(
            impl: *anyopaque,
            req: HttpClient.Request,
            _: std.mem.Allocator,
            _: *const fn (?*anyopaque, HttpClient.Response) void,
            on_error: *const fn (?*anyopaque, HttpClient.HttpError) void,
            ctx: ?*anyopaque,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(impl));
            self.result = self.copy(req);
            on_error(ctx, .{ .kind = .aborted, .message = "captured" });
        }

        fn copy(self: *@This(), req: HttpClient.Request) !Captured {
            const json = req.body orelse return error.NoRequest;
            if (json.len < 3 or json[json.len - 1] != '}') return error.NoRequest;
            var out: Captured = .{
                .url = try self.arena.dupe(u8, req.url),
                .body = try std.mem.concat(self.arena, u8, &.{
                    json[0 .. json.len - 1],
                    ",\"stream\":true,\"stream_options\":{\"include_usage\":true}}",
                }),
                .authorization = null,
                .extra_headers = &.{},
            };
            var extra: std.ArrayList(std.http.Header) = .empty;
            for (req.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "content-type") or
                    std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) continue;
                const value = try self.arena.dupe(u8, h.value);
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                    out.authorization = value;
                } else try extra.append(self.arena, .{ .name = try self.arena.dupe(u8, h.name), .value = value });
            }
            out.extra_headers = extra.items;
            return out;
        }

        fn onResult(ctx: ?*anyopaque, result: lm.LanguageModelV3.GenerateResult) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (result == .failure) self.failure = result.failure;
        }
    };

    var headers = std.StringHashMap([]const u8).init(arena);
    var has_authorization = false;
    if (options.headers) |given| {
        var it = given.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "authorization")) has_authorization = true;
            try headers.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    if (!has_authorization) if (cfg.api_key) |key| {
        try headers.put("Authorization", try std.fmt.allocPrint(arena, "Bearer {s}", .{key}));
    };
    var call = options;
    call.headers = headers;
    call.error_diagnostic = null;

    var capture: Capture = .{ .arena = arena };
    var hf = HuggingFaceProvider.init(arena, .{
        .base_url = cfg.base_url,
        .http_client = .{ .vtable = &Capture.vtable, .impl = &capture },
    });
    var model = hf.languageModel(route);
    model.doGenerate(call, arena, Capture.onResult, &capture);
    return capture.result catch |err| if (err == error.NoRequest) capture.failure else err;
}

/// Turns a stream back into a `doGenerate` result.
const Collector = struct {
    allocator: std.mem.Allocator,
    content: std.ArrayList(lm.LanguageModelV3Content) = .empty,
    text: std.ArrayList(u8) = .empty,
    id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    done: ?lm.LanguageModelV3StreamPart.Finish = null,
    err: ?anyerror = null,

    fn onPart(ctx: ?*anyopaque, part: lm.LanguageModelV3StreamPart) void {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        self.take(part) catch |err| {
            self.err = err;
        };
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        self.err = err;
    }

    fn onComplete(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {}

    fn take(self: *Collector, part: lm.LanguageModelV3StreamPart) !void {
        const a = self.allocator;
        switch (part) {
            .response_metadata => |m| {
                if (m.id) |s| self.id = try a.dupe(u8, s);
                if (m.model_id) |s| self.model = try a.dupe(u8, s);
            },
            .text_delta => |d| try self.text.appendSlice(a, d.delta),
            .text_end => {
                try self.content.ensureUnusedCapacity(a, 1);
                self.content.appendAssumeCapacity(.{ .text = .{ .text = try self.text.toOwnedSlice(a) } });
            },
            .tool_call => |call| {
                try self.content.ensureUnusedCapacity(a, 1);
                const id = try a.dupe(u8, call.tool_call_id);
                errdefer a.free(id);
                const name = try a.dupe(u8, call.tool_name);
                errdefer a.free(name);
                self.content.appendAssumeCapacity(.{ .tool_call = .{
                    .tool_call_id = id,
                    .tool_name = name,
                    .input = try a.dupe(u8, call.input),
                } });
            },
            .finish => |f| self.done = f,
            else => {},
        }
    }

    fn finish(self: *Collector) !lm.LanguageModelV3.GenerateSuccess {
        const a = self.allocator;
        errdefer {
            for (self.content.items) |*c| c.deinit(a);
            self.content.deinit(a);
            self.text.deinit(a);
            if (self.id) |s| a.free(s);
            if (self.model) |s| a.free(s);
        }
        if (self.err) |err| return err;
        const done = self.done orelse return error.InvalidResponse;
        return .{
            .content = try self.content.toOwnedSlice(a),
            .finish_reason = done.finish_reason,
            .usage = done.usage,
            .response = .{ .metadata = .{ .id = self.id, .model_id = self.model } },
        };
    }
};
