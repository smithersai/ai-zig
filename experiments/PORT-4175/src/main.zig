//! vxembed: embed a text file, one document per line, with Vertex AI.
const std = @import("std");
const ai = @import("ai");
const provider = @import("provider");
const utils = @import("provider-utils");
const vertex = @import("google-vertex");
const engine = @import("engine.zig");
const current = @import("current.zig");
const stream_parser = @import("stream_parser.zig");
const Store = @import("store.zig").Store;

const usage =
    \\vxembed <run|baseline|parse-bench> [--flag value]...
    \\  --corpus FILE       UTF-8 text, one document per line
    \\  --out FILE          result and journal; run again to resume
    \\  --project P --location L, or --base-url URL (.../publishers/google)
    \\  --model M           default text-embedding-005
    \\  --dim N             default 768
    \\  --task-type T       default RETRIEVAL_DOCUMENT
    \\  --workers N         default 32
    \\  --batch N           default 250; use 1 for gemini-embedding-001
    \\  --token-file FILE   bearer token, read again when the service answers 401
    \\  --timeout-ms N --attempts N --no-progress-ms N
    \\  --decoder D         stream (default) or dom
    \\With no --token-file, GOOGLE_VERTEX_API_KEY is sent when it is set.
    \\baseline runs the SDK's embedMany. parse-bench decodes the response body in --corpus.
    \\
;

const Args = struct {
    corpus: []const u8 = "",
    out: []const u8 = "",
    project: []const u8 = "",
    location: []const u8 = "us-central1",
    base_url: []const u8 = "",
    model: []const u8 = "text-embedding-005",
    dim: u32 = 768,
    task_type: []const u8 = "RETRIEVAL_DOCUMENT",
    workers: u16 = 32,
    batch: u16 = 250,
    token_file: []const u8 = "",
    timeout_ms: u32 = 120_000,
    attempts: u16 = 8,
    no_progress_ms: u32 = 600_000,
    decoder: []const u8 = "stream",

    fn parse(argv: []const [:0]const u8) !Args {
        var a: Args = .{};
        var i: usize = 0;
        next: while (i < argv.len) : (i += 2) {
            if (i + 1 == argv.len or !std.mem.startsWith(u8, argv[i], "--")) return error.Usage;
            inline for (@typeInfo(Args).@"struct".field_names) |name| {
                const flag = comptime flag: {
                    var buf = name[0..name.len].*;
                    std.mem.replaceScalar(u8, &buf, '_', '-');
                    break :flag buf;
                };
                if (std.mem.eql(u8, argv[i][2..], &flag)) {
                    const T = @TypeOf(@field(a, name));
                    @field(a, name) = if (T == []const u8) argv[i + 1] else std.fmt.parseInt(T, argv[i + 1], 10) catch return error.Usage;
                    continue :next;
                }
            }
            return error.Usage;
        }
        return a;
    }
};

const TokenFile = struct {
    io: std.Io,
    path: []const u8,

    fn fetch(ctx: ?*anyopaque, buf: []u8) anyerror![]const u8 {
        const t: *TokenFile = @ptrCast(@alignCast(ctx.?));
        return std.mem.trim(u8, try std.Io.Dir.cwd().readFile(t.io, t.path, buf), " \t\r\n");
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) return fail(usage, .{});
    var a = Args.parse(argv[2..]) catch return fail(usage, .{});
    if (a.corpus.len == 0) return fail(usage, .{});

    const file = try std.Io.Dir.cwd().openFile(io, a.corpus, .{});
    defer file.close(io);
    const size = std.math.cast(usize, try file.length(io)) orelse return error.FileTooBig;
    var map: ?std.Io.File.MemoryMap = if (size == 0) null else try file.createMemoryMap(io, .{ .len = size, .protection = .{ .read = true }, .populate = false });
    defer if (map) |*m| m.destroy(io);
    const text: []const u8 = if (map) |m| m.memory else "";

    if (std.mem.eql(u8, argv[1], "parse-bench")) return parseBench(io, gpa, text, a.dim);
    if (a.out.len == 0) return fail(usage, .{});
    if (a.base_url.len == 0) {
        const key = init.environ_map.get("GOOGLE_VERTEX_API_KEY");
        if (a.project.len == 0 and (key == null or a.token_file.len > 0)) return fail("--project or --base-url is required\n", .{});
        a.base_url = try vertex.buildBaseUrl(arena, a.project, a.location, if (a.token_file.len > 0) null else key);
    }

    const corpus = try engine.Corpus.init(gpa, text);
    defer corpus.deinit(gpa);

    var token_file: TokenFile = .{ .io = io, .path = a.token_file };
    const options: engine.Options = .{
        .base_url = a.base_url,
        .model = a.model,
        .dim = a.dim,
        .task_type = if (a.task_type.len == 0) null else a.task_type,
        .workers = a.workers,
        .max_instances = a.batch,
        .request_timeout_ms = a.timeout_ms,
        .max_attempts = a.attempts,
        .no_progress_ms = a.no_progress_ms,
        .decoder = std.meta.stringToEnum(@FieldType(engine.Options, "decoder"), a.decoder) orelse return fail(usage, .{}),
        .credential = if (a.token_file.len > 0)
            .{ .token = .{ .ctx = &token_file, .fetch = TokenFile.fetch } }
        else if (init.environ_map.get("GOOGLE_VERTEX_API_KEY")) |key| .{ .api_key = key } else .none,
    };

    var store = Store.open(io, gpa, a.out, corpus.len(), a.dim, engine.fingerprint(corpus, options)) catch |err| switch (err) {
        error.OutputBelongsToOtherInput => return fail("{s} was made from another corpus, model or dimension\n", .{a.out}),
        error.OutputInUse => return fail("{s} is being written by another process\n", .{a.out}),
        error.OutputUnusable => return fail("{s} is not a usable result file\n", .{a.out}),
        else => return err,
    };

    if (std.mem.eql(u8, argv[1], "baseline")) return baseline(io, gpa, corpus, &store, a);
    if (!std.mem.eql(u8, argv[1], "run")) return fail(usage, .{});

    const started = std.Io.Clock.awake.now(io);
    const result = try engine.run(io, gpa, corpus, &store, options);
    try store.finish(gpa);
    const ms = started.untilNow(io, .awake).toMilliseconds();

    var buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buf);
    try out.interface.print("{{\"ms\":{d},\"failure\":{f},\"report\":{f}}}\n", .{
        ms,
        std.json.fmt(if (result.failure) |f| @as(?[]const u8, @errorName(f)) else null, .{}),
        std.json.fmt(result.report, .{}),
    });
    try out.interface.flush();
    if (result.failure) |f| return fail("stopped: {s}\n{s}\n", .{ @errorName(f), result.detail_buf[0..result.detail_len] });
    // Incomplete but resumable.
    return if (result.report.pending > 0) 3 else 0;
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print(fmt, args);
    return 1;
}

/// The same task through `ai.embedMany`, written to the same file format.
fn baseline(io: std.Io, gpa: std.mem.Allocator, corpus: engine.Corpus, store: *Store, a: Args) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var token_buf: [8192]u8 = undefined;
    var token_file: TokenFile = .{ .io = io, .path = a.token_file };

    var http: utils.http.std_client.StdHttpClient = .initWithIo(gpa, io);
    var model: current.Model = .{
        .allocator = gpa,
        .url = try std.fmt.allocPrint(arena, "{s}/models/{s}:predict", .{ a.base_url, a.model }),
        .model_id = a.model,
        .dim = a.dim,
        .authorization = if (a.token_file.len == 0) null else try std.fmt.allocPrint(arena, "Bearer {s}", .{try TokenFile.fetch(&token_file, &token_buf)}),
        .http_client = http.asInterface(),
        .max_per_call = a.batch,
    };
    var iface = provider.asEmbeddingModel(current.Model, &model);

    const values = try arena.alloc([]const u8, corpus.len());
    for (values, 0..) |*v, i| v.* = corpus.doc(i);

    const started = std.Io.Clock.awake.now(io);
    const result = ai.embedMany(gpa, .{ .model = &iface, .values = values }) catch |err|
        return fail("embedMany failed after {d} ms: {s}\n", .{ started.untilNow(io, .awake).toMilliseconds(), @errorName(err) });

    const row = try arena.alloc(f32, a.dim);
    for (result.embeddings, 0..) |e, i| {
        for (row, e.values) |*d, s| d.* = @floatCast(s);
        try store.commit(&.{@intCast(i)}, row, &.{.done});
    }
    try store.finish(gpa);
    const ms = started.untilNow(io, .awake).toMilliseconds();
    var buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buf);
    try out.interface.print("{{\"ms\":{d},\"failure\":null,\"report\":{{\"rows\":{d},\"done\":{d}}}}}\n", .{ ms, corpus.len(), result.embeddings.len });
    try out.interface.flush();
    return 0;
}

/// CPU time to turn one captured response body into f32 rows.
fn parseBench(io: std.Io, gpa: std.mem.Allocator, body: []const u8, dim: u32) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const parsed = try vertex.VertexPredictEmbeddingResponse.fromJson(arena.allocator(), body);
    const n = parsed.value.predictions.?.len;
    const want = try gpa.alloc(f32, n * dim);
    defer gpa.free(want);
    for (parsed.value.predictions.?, 0..) |p, i| @memcpy(want[i * dim ..][0..dim], p.embeddings.?.values.?);
    const got = try gpa.alloc(f32, n * dim);
    defer gpa.free(got);
    const infos = try gpa.alloc(stream_parser.RowInfo, n);
    defer gpa.free(infos);

    const rounds = 15;
    var best = [2]i96{ std.math.maxInt(i96), std.math.maxInt(i96) };
    for (0..rounds) |_| {
        _ = arena.reset(.retain_capacity);
        var t = std.Io.Clock.cpu_thread.now(io);
        const p = try vertex.VertexPredictEmbeddingResponse.fromJson(arena.allocator(), body);
        std.mem.doNotOptimizeAway(p.value.predictions.?.ptr);
        best[0] = @min(best[0], t.untilNow(io, .cpu_thread).toNanoseconds());

        t = std.Io.Clock.cpu_thread.now(io);
        var r: std.Io.Reader = .fixed(body);
        try stream_parser.decode(&r, got, dim, infos);
        std.mem.doNotOptimizeAway(got.ptr);
        best[1] = @min(best[1], t.untilNow(io, .cpu_thread).toNanoseconds());
    }
    const same = std.mem.eql(u8, std.mem.sliceAsBytes(want), std.mem.sliceAsBytes(got));
    std.debug.print("{{\"bytes\":{d},\"rows\":{d},\"bit_identical\":{},\"std_json_ms\":{d:.2},\"stream_ms\":{d:.2},\"std_json_mb_s\":{d:.0},\"stream_mb_s\":{d:.0}}}\n", .{
        body.len,                                                                   n,                                      same,
        @as(f64, @floatFromInt(best[0])) / 1e6,                                     @as(f64, @floatFromInt(best[1])) / 1e6, @as(f64, @floatFromInt(body.len)) * 1e3 / @as(f64, @floatFromInt(best[0])),
        @as(f64, @floatFromInt(body.len)) * 1e3 / @as(f64, @floatFromInt(best[1])),
    });
    return if (same) 0 else 1;
}

test {
    _ = engine;
    _ = @import("store.zig");
    _ = @import("stream_parser.zig");
    _ = @import("float.zig");
}
