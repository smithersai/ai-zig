//! Plays one assistant turn in real time through one design and prints JSON.
//! Audio "plays" by pulling 10 ms frames on the wall clock, as a sound card does.
const std = @import("std");
const live = @import("live");
const hume = @import("hume");
const ai = @import("ai");
const provider_utils = @import("provider-utils");
const Io = std.Io;

const rate = 48_000;
const frame = rate / 100;

const Design = enum { today, whole, sentence, http, duplex };

const Args = struct {
    design: Design = .duplex,
    url: []const u8 = "",
    /// Consumed by the mock server only: session id, delay and fault settings.
    header: []const u8 = "",
    text: []const u8 = "",
    out: []const u8 = "",
    ca: []const u8 = "",
    @"token-ms": u32 = 30,
    /// Delay from the end of the user's speech to the first token.
    @"think-ms": u32 = 300,
    /// Open the connection when the user stops speaking, not at the first token.
    warm: u32 = 1,
    /// Interrupt after this much audio has played; 0 plays to the end.
    @"interrupt-ms": u32 = 0,
};

const Player = struct {
    io: Io,
    ledger: *live.Ledger,
    gpa: std.mem.Allocator,
    interrupt_ms: u64,
    pcm: std.ArrayList(i16) = .empty,
    first_audio: ?Io.Timestamp = null,
    heard: ?live.Heard = null,
    interrupted: std.atomic.Value(bool) = .init(false),
    interrupt_ns: i96 = 0,
    after_interrupt: usize = 0,

    fn run(self: *Player) anyerror!void {
        var due = Io.Timestamp.now(self.io, .awake);
        var tail: usize = 0;
        while (tail < 30) {
            var out: [frame]i16 = undefined;
            const n = self.ledger.pull(&out);
            if (n > 0 and self.first_audio == null) self.first_audio = .now(self.io, .awake);
            if (self.heard != null) {
                self.after_interrupt += n;
                tail += 1;
            } else {
                if (n > 0) try self.pcm.appendSlice(self.gpa, out[0..n]);
                if (self.interrupt_ms > 0 and self.pcm.items.len * 1000 / rate >= self.interrupt_ms) {
                    const before = Io.Timestamp.now(self.io, .awake);
                    self.heard = try self.ledger.interrupt(self.gpa);
                    self.interrupt_ns = before.untilNow(self.io, .awake).toNanoseconds();
                    self.interrupted.store(true, .release);
                } else if (self.ledger.ended()) return;
            }
            due = due.addDuration(.fromMilliseconds(10));
            const wait = Io.Timestamp.now(self.io, .awake).durationTo(due);
            if (wait.toNanoseconds() > 0) try self.io.sleep(wait, .awake);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args: Args = .{};
    var it = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = it.next();
    while (it.next()) |raw| {
        const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return error.BadArgument;
        inline for (@typeInfo(Args).@"struct".field_names, @typeInfo(Args).@"struct".field_types) |name, T| {
            if (std.mem.eql(u8, raw[0..eq], "--" ++ name)) @field(args, name) = switch (T) {
                Design => std.meta.stringToEnum(Design, raw[eq + 1 ..]) orelse return error.BadArgument,
                u32 => try std.fmt.parseInt(u32, raw[eq + 1 ..], 10),
                else => raw[eq + 1 ..],
            };
        }
    }
    if (args.design == .today) return today(io, gpa, args);

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    if (args.ca.len > 0) {
        client.now = Io.Timestamp.now(io, .real);
        try client.ca_bundle.addCertsFromFilePathAbsolute(gpa, io, client.now.?, args.ca);
    }
    var ledger = live.Ledger.init(gpa, io, rate);
    defer ledger.deinit();
    const options: live.Options = .{
        .base_url = args.url,
        .api_key = "synthetic-key",
        .voice_id = "synthetic-voice",
        .extra_header = .{ .name = "x-bench", .value = args.header },
    };
    const start = Io.Timestamp.now(io, .awake);
    if (args.design == .duplex) {
        var t: live.Duplex = .{ .gpa = gpa, .client = &client, .ledger = &ledger, .options = options };
        if (args.warm == 1) try t.start();
        try play(live.Duplex, &t, .paced, &ledger, io, gpa, args, start);
    } else {
        var sdk = provider_utils.http.std_client.StdHttpClient.initWithIo(gpa, io);
        var t: live.HttpSpeaker = .{
            .gpa = gpa,
            .io = io,
            .engine = if (args.design == .http) .{ .pooled = &client } else .{ .sdk = sdk.asInterface() },
            .ledger = &ledger,
            .options = options,
        };
        if (args.design == .http and args.warm == 1) try live.HttpSpeaker.warm(&client, options);
        const policy: live.hume.Policy = switch (args.design) {
            .whole => .whole,
            .sentence => .sentence,
            else => .paced,
        };
        try play(live.HttpSpeaker, &t, policy, &ledger, io, gpa, args, start);
    }
}

fn play(
    comptime T: type,
    transport: *T,
    policy: live.hume.Policy,
    ledger: *live.Ledger,
    io: Io,
    gpa: std.mem.Allocator,
    args: Args,
    start: Io.Timestamp,
) !void {
    var player: Player = .{ .io = io, .ledger = ledger, .gpa = gpa, .interrupt_ms = args.@"interrupt-ms" };
    defer player.pcm.deinit(gpa);
    var turn: live.Turn(T) = .{ .gpa = gpa, .transport = transport, .ledger = ledger, .policy = policy };
    defer turn.deinit();

    const elapsed = start.untilNow(io, .awake).toMilliseconds();
    if (elapsed < args.@"think-ms") try io.sleep(.fromMilliseconds(args.@"think-ms" - elapsed), .awake);
    const first_token = Io.Timestamp.now(io, .awake);
    if (T == live.Duplex and args.warm == 0) try transport.start();
    var playing = try io.concurrent(Player.run, .{&player});

    // One word per token, on an absolute schedule.
    var rest: []const u8 = args.text;
    var due = first_token;
    while (rest.len > 0 and !player.interrupted.load(.acquire)) {
        const cut = if (std.mem.indexOfScalar(u8, rest, ' ')) |i| i + 1 else rest.len;
        try turn.token(rest[0..cut]);
        rest = rest[cut..];
        due = due.addDuration(.fromMilliseconds(args.@"token-ms"));
        while (Io.Timestamp.now(io, .awake).nanoseconds < due.nanoseconds) {
            try turn.tick();
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
    if (!player.interrupted.load(.acquire)) try turn.finish();
    if (args.@"interrupt-ms" > 0) {
        while (!player.interrupted.load(.acquire) and !ledger.ended()) try io.sleep(.fromMilliseconds(1), .awake);
        transport.abort();
    }
    try playing.await(io);
    transport.deinit();

    if (args.out.len > 0) try Io.Dir.cwd().writeFile(io, .{ .sub_path = args.out, .data = std.mem.sliceAsBytes(player.pcm.items) });
    const heard = player.heard orelse try ledger.interrupt(gpa);
    defer gpa.free(heard.text);
    try print(io, .{
        .design = @tagName(args.design),
        .first_audio_ms = if (player.first_audio) |t| first_token.durationTo(t).toMilliseconds() else null,
        .gap_ms = ledger.gap * 1000 / rate,
        .played_ms = player.pcm.items.len * 1000 / rate,
        .received_ms = ledger.received * 1000 / rate,
        .commits = turn.commits,
        .failures = if (T == live.Duplex) @intFromBool(transport.failure != null) else transport.failures.load(.monotonic),
        .reconnects = if (T == live.Duplex) transport.reconnects else 0,
        .heard = heard.text,
        .heard_exact = heard.exact,
        .generated = ledger.source.items,
        .interrupt_ns = @as(i64, @intCast(player.interrupt_ns)),
        .samples_after_interrupt = player.after_interrupt,
    });
}

/// What the unmodified SDK does with the same request.
fn today(io: Io, gpa: std.mem.Allocator, args: Args) !void {
    var provider = hume.createHumeWithSettings(gpa, .{ .base_url = args.url, .api_key = "synthetic-key" });
    defer provider.deinit();
    const outcome = switch (provider.asProvider().speechModel("octave-2")) {
        .failure => |err| @errorName(err),
        else => "model returned",
    };
    const Seen = struct {
        bytes: usize = 0,
        completed: bool = false,
        errors: usize = 0,
        fn chunk(data: []const u8, ctx: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.bytes += data.len;
        }
        fn fail(_: anyerror, ctx: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.errors += 1;
        }
        fn done(ctx: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.completed = true;
        }
    };
    var seen: Seen = .{};
    // Hume offers no model to pass; streamSpeech never reads this field.
    var model: @typeInfo(@FieldType(ai.generate_speech.StreamSpeechOptions, "model")).pointer.child = undefined;
    try ai.streamSpeech(gpa, .{ .model = &model, .text = args.text, .callbacks = .{
        .on_chunk = Seen.chunk,
        .on_error = Seen.fail,
        .on_complete = Seen.done,
        .context = &seen,
    } });
    try print(io, .{
        .design = "today",
        .speech_model = outcome,
        .stream_audio_bytes = seen.bytes,
        .stream_reported_complete = seen.completed,
        .stream_errors = seen.errors,
    });
}

fn print(io: Io, value: anytype) !void {
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    try out.interface.print("{f}\n", .{std.json.fmt(value, .{})});
    try out.interface.flush();
}
