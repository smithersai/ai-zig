//! pplx-lab: runs one question through one design and prints what the
//! application receives, as JSON lines with the time since the call started.
//!
//!   pplx-lab <original|stack|evidence|overlap> <base-url> <question> [api-key]
//!   pplx-lab demo <base-url> <question> [api-key]     rendered answer
//!   pplx-lab cpu <claims>                             ledger cost per delta
const std = @import("std");
const sdk = @import("provider");
const utils = @import("provider-utils");
const perplexity = @import("perplexity");
const agent = @import("agent.zig");
const evidence = @import("evidence.zig");
const lm = sdk.language_model;

const Run = struct {
    io: std.Io,
    out: *std.Io.Writer,
    start: std.Io.Timestamp,

    fn emit(self: *Run, kind: []const u8, value: anytype) !void {
        const t: i64 = @intCast(@divTrunc(self.start.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds, 1000));
        try std.json.Stringify.value(.{ .us = t, .k = kind, .v = value }, .{}, self.out);
        try self.out.writeByte('\n');
        try self.out.flush();
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(init.io, &buf);
    const out = &file.interface;
    defer out.flush() catch {};
    if (args.len == 3 and std.mem.eql(u8, args[1], "cpu")) return cpu(gpa, init.io, out, try std.fmt.parseInt(usize, args[2], 10));
    if (args.len < 4) {
        try out.writeAll("usage: pplx-lab <original|stack|evidence|overlap|demo> <base-url> <question> [api-key]\n");
        return;
    }
    const mode = args[1];
    const key: ?[]const u8 = if (args.len > 4) args[4] else null;

    var http = utils.http.std_client.StdHttpClient.initWithIo(gpa, init.io);
    defer http.deinit();
    var diag: sdk.ErrorDiagnostic = .{};
    const options: lm.LanguageModelV3CallOptions = .{
        .prompt = &.{.{ .role = .user, .content = .{ .user = &.{.{ .text = .{ .text = args[3] } }} } }},
        .error_diagnostic = &diag,
    };
    var run: Run = .{ .io = init.io, .out = out, .start = std.Io.Clock.awake.now(init.io) };

    if (std.mem.eql(u8, mode, "original")) {
        // The shipped package, through its public API, settings included.
        var provider = perplexity.createPerplexityWithSettings(gpa, .{ .base_url = args[2], .api_key = key, .http_client = http.asInterface() });
        defer provider.deinit();
        var model = provider.languageModel("sonar-pro");
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const Got = struct {
            fn f(ctx: ?*anyopaque, r: lm.LanguageModelV3.GenerateResult) void {
                const slot: *?lm.LanguageModelV3.GenerateResult = @ptrCast(@alignCast(ctx.?));
                slot.* = r;
            }
        };
        var result: ?lm.LanguageModelV3.GenerateResult = null;
        model.asLanguageModel().doGenerate(options, arena.allocator(), Got.f, &result);
        switch (result.?) {
            .success => |ok| {
                for (ok.content) |part| switch (part) {
                    .text => |t| try run.emit("text", t.text),
                    .source => |s| try run.emit("source", .{ .id = s.id, .url = s.data.url.url }),
                    else => {},
                };
                try run.emit("end", ok.finish_reason.toString());
            },
            .failure => |err| try run.emit("error", .{ .name = @errorName(err), .message = diag.message() }),
        }
        return;
    }

    var model: agent.AgentModel = .{ .allocator = gpa, .model_id = "low", .settings = .{ .base_url = args[2], .api_key = key, .http_client = http.asInterface() } };
    if (std.mem.eql(u8, mode, "stack")) {
        const On = struct {
            fn part(ctx: ?*anyopaque, p: lm.LanguageModelV3StreamPart) void {
                const r: *Run = @ptrCast(@alignCast(ctx.?));
                (switch (p) {
                    .text_delta => |d| r.emit("text", d.delta),
                    .source => |s| r.emit("source", .{ .id = s.id, .url = s.data.url.url }),
                    .finish => |f| r.emit("end", f.finish_reason.toString()),
                    else => {},
                }) catch {};
            }
            fn fail(_: ?*anyopaque, _: anyerror) void {}
            fn done(_: ?*anyopaque, _: ?lm.LanguageModelV3.StreamCompleteInfo) void {}
        };
        model.asLanguageModel().doStream(options, gpa, .{ .on_part = On.part, .on_error = On.fail, .on_complete = On.done, .ctx = &run });
        if (diag.kind != .none) try run.emit("error", .{ .name = @tagName(diag.kind), .message = diag.message() });
        return;
    }

    const demo = std.mem.eql(u8, mode, "demo");
    const App = struct {
        run: *Run,
        ledger: evidence.Ledger,
        demo: bool,

        fn onEvent(ctx: *anyopaque, event: agent.Event) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .text => |t| {
                    if (!s.demo) {
                        try s.run.emit("text", t);
                        return s.ledger.addText(t);
                    }
                    // Check first here, so that a verdict lands behind its own
                    // sentence and not behind the word that confirmed its end.
                    try s.ledger.addText(t);
                    try writeSafe(s.run.out, t);
                    try s.run.out.flush();
                },
                .source => |src| {
                    if (!s.demo) try s.run.emit("source", .{ .id = src.id, .url = src.url });
                    try s.ledger.addSource(src);
                },
                .sources_end => try s.ledger.sourcesReady(),
            }
        }

        fn onClaim(ctx: *anyopaque, c: evidence.Claim) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (!s.demo) return s.run.emit("claim", .{ .start = c.start, .end = c.end, .verdict = @tagName(c.verdict), .warn = c.verdict.warns(), .source = c.source, .quote = c.quote });
            if (c.verdict == .uncited) return;
            try s.run.out.writeAll(if (c.verdict == .supported) " (ok: \"" else "\n   !! ");
            if (c.verdict != .supported) try s.run.out.print("{s}", .{switch (c.verdict) {
                .contradicted => "the cited source says otherwise",
                .misattributed => "wrong source cited; this one backs it",
                .unsupported => "not found in the cited source text",
                .missing_source => "the cited source does not exist in this answer",
                .unverifiable => "the cited source came without usable text",
                else => "",
            }});
            if (c.quote.len > 0) {
                if (c.verdict != .supported) try s.run.out.print(" [{?d}]: \"", .{c.source});
                try writeSafe(s.run.out, c.quote);
                try s.run.out.writeByte('"');
            }
            try s.run.out.writeAll(if (c.verdict == .supported) ")\n" else "\n");
            try s.run.out.flush();
        }
    };
    var app: App = .{ .run = &run, .demo = demo, .ledger = undefined };
    app.ledger = evidence.Ledger.init(gpa, .{ .ctx = &app, .on_claim = App.onClaim });
    defer app.ledger.deinit();
    if (std.mem.eql(u8, mode, "overlap")) app.ledger.method = .overlap;
    if (model.stream(options, .{ .ctx = &app, .on_event = App.onEvent })) |finish| {
        try app.ledger.finish();
        if (demo) try out.print("\n[{s}]\n", .{finish.reason.toString()}) else try run.emit("end", finish.reason.toString());
    } else |err| {
        if (demo) try out.print("\n[INCOMPLETE ANSWER: {s}: {s}]\n", .{ @errorName(err), diag.message() orelse "" }) else try run.emit("error", .{ .name = @errorName(err), .message = diag.message() });
    }
}

/// Provider text must not control the terminal.
fn writeSafe(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| try out.writeByte(if (c < 0x20 and c != '\n' and c != '\t' or c == 0x7f) '?' else c);
}

fn cpu(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, claims: usize) !void {
    const Count = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque, _: evidence.Claim) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.n += 1;
        }
    };
    var count: Count = .{};
    var ledger = evidence.Ledger.init(gpa, .{ .ctx = &count, .on_claim = Count.f });
    defer ledger.deinit();
    const clock = std.Io.Clock.awake;
    // 20 sources of 40 sentences, about 3 KB each.
    const t0 = clock.now(io);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (1..21) |s| {
        text.clearRetainingCapacity();
        for (0..40) |k| try text.print(gpa, "Station {d} recorded {d} visitors during season {d} despite heavy rainfall and road works. ", .{ s, s * 1000 + k, k });
        var url: [32]u8 = undefined;
        try ledger.addSource(.{ .id = @intCast(s), .url = try std.fmt.bufPrint(&url, "https://s{d}.example", .{s}), .snippet = text.items });
    }
    const t1 = clock.now(io);
    var worst: i96 = 0;
    for (0..claims) |c| {
        var line: [160]u8 = undefined;
        const s = c % 20 + 1;
        const sentence = try std.fmt.bufPrint(&line, "Station {d} recorded {d} visitors during season {d}.[{d}] ", .{ s, s * 1000 + c % 40, c % 40, s });
        var i: usize = 0;
        while (i < sentence.len) : (i += 4) {
            const before = clock.now(io);
            try ledger.addText(sentence[i..@min(i + 4, sentence.len)]);
            worst = @max(worst, before.durationTo(clock.now(io)).nanoseconds);
        }
    }
    try ledger.finish();
    const t2 = clock.now(io);
    try std.json.Stringify.value(.{
        .claims = count.n,
        .index_us = @as(i64, @intCast(@divTrunc(t0.durationTo(t1).nanoseconds, 1000))),
        .us_per_claim = @as(f64, @floatFromInt(@as(i64, @intCast(t1.durationTo(t2).nanoseconds)))) / 1000 / @as(f64, @floatFromInt(claims)),
        .worst_delta_us = @as(i64, @intCast(@divTrunc(worst, 1000))),
    }, .{}, out);
    try out.writeByte('\n');
}
