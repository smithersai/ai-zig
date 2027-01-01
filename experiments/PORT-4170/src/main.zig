const std = @import("std");
const Io = std.Io;
const ai = @import("ai");
const fal = @import("fal");
const provider = @import("provider");
const utils = @import("provider-utils");
const engine = @import("engine.zig");
const sync = @import("sync.zig");
const QueueImageModel = @import("queue_model.zig").QueueImageModel;

const usage =
    \\usage: falq <command> --out DIR [options]
    \\
    \\  run      durable queue engine (candidate)
    \\  sync     blocking endpoint on the current SDK stack (baseline)
    \\  sdk      one ai.generateImage call through each of today / sync / queue
    \\
    \\  --jobs FILE            one {"name","model","input"} object per line
    \\  --queue-url URL        default https://queue.fal.run
    \\  --sync-url URL         default https://fal.run
    \\  --workers N            concurrent connections (default 8)
    \\  --in-flight N          submitted-but-uncollected jobs, run only (default 256)
    \\  --deadline-ms N        stop then; rerun to collect the rest, run only
    \\  --api-timeout-ms N     per queue request (default 30000), run only
    \\  --resubmit-ambiguous   may buy a generation twice, run only
    \\  --retry-failed         buy failed jobs again, run only
    \\
    \\The key is read from FAL_KEY. Exit status: 0 all done, 3 some not done.
    \\
;

const Options = struct {
    command: []const u8 = "",
    jobs: ?[]const u8 = null,
    out: ?[]const u8 = null,
    sync_url: []const u8 = "https://fal.run",
    cfg: engine.Config = .{ .api_key = "" },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const o = parseArgs(init) catch {
        try Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    };
    const dir = try Io.Dir.cwd().createDirPathOpen(init.io, o.out.?, .{});

    if (std.mem.eql(u8, o.command, "sdk")) return sdkDemo(init, dir, o);
    const text = try Io.Dir.cwd().readFileAlloc(init.io, o.jobs orelse return error.MissingJobs, arena, .limited(64 << 20));
    const jobs = try parseJobs(arena, text);
    if (std.mem.eql(u8, o.command, "run")) return runQueue(init, dir, o, jobs);
    if (std.mem.eql(u8, o.command, "sync")) return runSync(init, dir, o, jobs);
    try Io.File.stderr().writeStreamingAll(init.io, usage);
    return 2;
}

fn parseArgs(init: std.process.Init) !Options {
    var it = init.minimal.args.iterate();
    _ = it.next();
    var o: Options = .{ .command = it.next() orelse return error.Usage };
    o.cfg.api_key = init.environ_map.get("FAL_KEY") orelse "";
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--resubmit-ambiguous")) {
            o.cfg.resubmit_ambiguous = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--retry-failed")) {
            o.cfg.retry_failed = true;
            continue;
        }
        const v = it.next() orelse return error.Usage;
        if (std.mem.eql(u8, arg, "--jobs")) o.jobs = v //
        else if (std.mem.eql(u8, arg, "--out")) o.out = v //
        else if (std.mem.eql(u8, arg, "--queue-url")) o.cfg.base_url = v //
        else if (std.mem.eql(u8, arg, "--sync-url")) o.sync_url = v //
        else if (std.mem.eql(u8, arg, "--workers")) o.cfg.workers = try std.fmt.parseInt(u16, v, 10) //
        else if (std.mem.eql(u8, arg, "--in-flight")) o.cfg.max_in_flight = try std.fmt.parseInt(u32, v, 10) //
        else if (std.mem.eql(u8, arg, "--api-timeout-ms")) o.cfg.api_timeout_ms = try std.fmt.parseInt(u64, v, 10) //
        else if (std.mem.eql(u8, arg, "--deadline-ms")) o.cfg.deadline_ms = try std.fmt.parseInt(u64, v, 10) //
        else return error.Usage;
    }
    if (o.out == null or o.cfg.workers == 0 or o.cfg.max_in_flight == 0) return error.Usage;
    return o;
}

fn parseJobs(a: std.mem.Allocator, text: []const u8) ![]const engine.Job {
    const Line = struct { name: []const u8, model: []const u8, input: std.json.Value };
    var jobs: std.ArrayList(engine.Job) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const v = try std.json.parseFromSliceLeaky(Line, a, line, .{});
        try jobs.append(a, .{
            .name = v.name,
            .model = v.model,
            .input = try std.json.Stringify.valueAlloc(a, v.input, .{}),
        });
    }
    return jobs.items;
}

fn print(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

/// Linux only, else 0. Not getrusage: its maxrss survives exec and so reports
/// the launching process when that one was larger.
fn peakRssKb(io: Io) u64 {
    var buf: [8192]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "/proc/self/status", &buf) catch return 0;
    const at = std.mem.find(u8, text, "VmHWM:") orelse return 0;
    var words = std.mem.tokenizeAny(u8, text[at + 6 ..], " \t\n");
    return std.fmt.parseInt(u64, words.next() orelse return 0, 10) catch 0;
}

fn runQueue(init: std.process.Init, dir: Io.Dir, o: Options, jobs: []const engine.Job) !u8 {
    const start = Io.Clock.awake.now(init.io);
    var e = try engine.Engine.init(init.gpa, init.io, dir, o.cfg);
    defer e.deinit();
    const outcomes = try e.run(jobs);
    var n: std.EnumArray(engine.State, u32) = .initFill(0);
    for (outcomes, jobs) |r, j| {
        n.getPtr(r.state).* += 1;
        if (r.state != .done) std.debug.print("{s}: {s} ({s})\n", .{ j.name, @tagName(r.state), r.why });
    }
    try print(init.io, "{f}\n", .{std.json.fmt(.{
        .mode = "queue",
        .wall_ms = start.untilNow(init.io, .awake).toMilliseconds(),
        .peak_rss_kb = peakRssKb(init.io),
        .done = n.get(.done),
        .failed = n.get(.failed),
        .ambiguous = n.get(.ambiguous),
        .unfinished = n.get(.pending) + n.get(.running),
        .torn_journal_bytes = e.log.torn_bytes,
        .stats = e.stats,
    }, .{})});
    return if (n.get(.done) == jobs.len) 0 else 3;
}

// --- baseline ---------------------------------------------------------------

const SyncBatch = struct {
    init: std.process.Init,
    dir: Io.Dir,
    o: Options,
    jobs: []const engine.Job,
    next: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),

    fn worker(b: *SyncBatch) void {
        while (true) {
            const i = b.next.fetchAdd(1, .monotonic);
            if (i >= b.jobs.len) return;
            const ok = for (0..3) |_| {
                if (b.one(b.jobs[i])) |_| break true else |_| {}
            } else false;
            if (ok) _ = b.done.fetchAdd(1, .monotonic);
        }
    }

    /// Skips work whose files exist, so reruns get the best a stateless client can do.
    fn one(b: *SyncBatch, job: engine.Job) !void {
        var arena_state: std.heap.ArenaAllocator = .init(b.init.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const io = b.init.io;
        const marker = try std.fmt.allocPrint(a, "{s}-0.png", .{job.name});
        if (b.dir.access(io, marker, .{})) |_| return else |_| {}

        var http = utils.http.std_client.StdHttpClient.initWithIo(b.init.gpa, io);
        defer http.deinit();
        const model: sync.SyncImageModel = .{
            .http = http.asInterface(),
            .base_url = b.o.sync_url,
            .api_key = b.o.cfg.api_key,
            .model_id = job.model,
        };
        _ = b.requests.fetchAdd(1, .monotonic);
        const images = try model.generateRaw(job.input, a);
        var i = images.len;
        while (i > 0) { // index 0 last: it marks completion
            i -= 1;
            const path = try std.fmt.allocPrint(a, "{s}-{d}.png", .{ job.name, i });
            const part = try std.fmt.allocPrint(a, "{s}.part", .{path});
            const dec = std.base64.standard.Decoder;
            const raw = try a.alloc(u8, try dec.calcSizeForSlice(images[i]));
            try dec.decode(raw, images[i]);
            try b.dir.writeFile(io, .{ .sub_path = part, .data = raw });
            try b.dir.rename(part, b.dir, path, io);
        }
    }
};

fn runSync(init: std.process.Init, dir: Io.Dir, o: Options, jobs: []const engine.Job) !u8 {
    const start = Io.Clock.awake.now(init.io);
    var b: SyncBatch = .{ .init = init, .dir = dir, .o = o, .jobs = jobs };
    var group: Io.Group = .init;
    defer group.cancel(init.io);
    for (0..@min(o.cfg.workers, jobs.len)) |_| try group.concurrent(init.io, SyncBatch.worker, .{&b});
    try group.await(init.io);
    const done = b.done.load(.monotonic);
    try print(init.io, "{f}\n", .{std.json.fmt(.{
        .mode = "sync",
        .wall_ms = start.untilNow(init.io, .awake).toMilliseconds(),
        .peak_rss_kb = peakRssKb(init.io),
        .done = done,
        .unfinished = jobs.len - done,
        .stats = .{ .submits = b.requests.load(.monotonic) },
    }, .{})});
    return if (done == jobs.len) 0 else 3;
}

// --- the same public SDK call, three providers --------------------------------

fn sdkDemo(init: std.process.Init, dir: Io.Dir, o: Options) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const id = "fal-ai/flux/dev";

    var today = fal.createFalWithSettings(init.gpa, .{ .api_key = o.cfg.api_key, .base_url = o.sync_url });
    defer today.deinit();
    switch (today.asProvider().imageModel(id)) {
        .success => return error.UpstreamChanged,
        .no_such_model => try print(io, "today: NoSuchModel\n", .{}),
        .failure => |err| try print(io, "today: {s}\n", .{@errorName(err)}),
    }

    var http = utils.http.std_client.StdHttpClient.initWithIo(init.gpa, io);
    defer http.deinit();
    var blocking: sync.SyncImageModel = .{ .http = http.asInterface(), .base_url = o.sync_url, .api_key = o.cfg.api_key, .model_id = id };
    var e = try engine.Engine.init(init.gpa, io, dir, o.cfg);
    defer e.deinit();
    var queued: QueueImageModel = .{ .engine = &e, .model_id = id, .name = "sdk" };

    var m1 = provider.asImageModel(sync.SyncImageModel, &blocking);
    var m2 = provider.asImageModel(QueueImageModel, &queued);
    for ([_]struct { []const u8, *provider.ImageModelV3 }{ .{ "sync", &m1 }, .{ "queue", &m2 }, .{ "queue-again", &m2 } }) |c| {
        const r = try ai.generateImage(a, .{ .model = c[1], .prompt = "a red kite", .n = 2, .seed = 7 });
        for (r.images) |img| {
            const raw = try img.getData(a);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
            try print(io, "{s}: {d} bytes sha256 {s}\n", .{ c[0], raw.len, &std.fmt.bytesToHex(digest, .lower) });
        }
    }
    return 0;
}

test {
    _ = engine;
    _ = @import("journal.zig");
    _ = @import("queue_model.zig");
}
