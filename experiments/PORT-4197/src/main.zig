//! port4197 <original|retry|cautious|ledger> <base_url> <jobs.jsonl> <out_dir> [name=value ...]
//! Makes each job's image appear at <out_dir>/<key>-0.png. Rerunning resumes.
const std = @import("std");
const ai = @import("ai");
const provider = @import("provider");
const replicate = @import("replicate");
const api = @import("api.zig");
const ledger = @import("ledger.zig");
const StatelessModel = @import("stateless.zig").StatelessModel;
const Transport = @import("transport.zig").Transport;

const Tuning = struct {
    in_flight: u32 = 32,
    /// Longest `Prefer: wait` for the stateless modes, in seconds.
    wait_s: u32 = 5,
    create_timeout_ms: u64 = 1500,
    settle_ms: u64 = 1500,
    feed_ms: u64 = 250,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 5) return error.Usage;
    var tune: Tuning = .{};
    for (args[5..]) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.Usage;
        const value = try std.fmt.parseInt(u32, arg[eq + 1 ..], 10);
        var known = false;
        inline for (@typeInfo(Tuning).@"struct".field_names) |f| {
            if (std.mem.eql(u8, f, arg[0..eq])) {
                @field(tune, f) = value;
                known = true;
            }
        }
        if (!known) return error.Usage;
    }

    var jobs: std.ArrayList(ledger.Job) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try std.Io.Dir.cwd().readFileAlloc(io, args[3], a, .limited(64 << 20)), '\n');
    while (lines.next()) |line| try jobs.append(a, try std.json.parseFromSliceLeaky(ledger.Job, a, line, .{}));
    try std.Io.Dir.cwd().createDirPath(io, args[4]);
    const dir = try std.Io.Dir.cwd().openDir(io, args[4], .{});

    const gpa = std.heap.smp_allocator;
    var transport = Transport.init(gpa, io);
    var cfg: api.Config = .{
        .base_url = args[2],
        .api_key = init.environ_map.get("REPLICATE_API_TOKEN") orelse "",
        .http = transport.asInterface(),
        .io = io,
        .create_timeout_ms = tune.create_timeout_ms,
    };

    const mode = std.meta.stringToEnum(enum { original, retry, cautious, ledger }, args[1]) orelse return error.Usage;
    if (mode == .ledger) {
        const l = try ledger.Ledger.open(gpa, cfg, .{
            .max_in_flight = tune.in_flight,
            .settle_ms = @intCast(tune.settle_ms),
            .feed_interval_ms = tune.feed_ms,
        }, dir, jobs.items);
        defer l.close();
        const s = try l.run();
        for (l.items) |item| if (item.state == .failed) std.debug.print("FAILED {s}: {s}\n", .{ item.job.key, item.reason });
        std.debug.print("done={d} failed={d} resumed={d} adopted={d}\n", .{ s.done, s.failed, s.resumed, s.adopted });
        if (s.failed > 0) std.process.exit(1);
        return;
    }

    // The long-poll holds the response open, so its deadline must be longer.
    cfg.create_timeout_ms += @as(u64, tune.wait_s) * 1000;
    var pool: Pool = .{ .gpa = gpa, .io = io, .dir = dir, .jobs = jobs.items, .cfg = cfg, .mode = switch (mode) {
        .original => .original,
        .retry => .{ .stateless = true },
        else => .{ .stateless = false },
    }, .wait_s = tune.wait_s };
    const threads = try a.alloc(std.Thread, @min(tune.in_flight, jobs.items.len));
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, Pool.worker, .{&pool});
    for (threads) |t| t.join();
    std.debug.print("done={d} failed={d}\n", .{ pool.done.load(.monotonic), pool.failed.load(.monotonic) });
    if (pool.failed.load(.monotonic) > 0) std.process.exit(1);
}

/// What a careful application writes around a blocking model: a thread per
/// image, atomic files, and no second purchase for a file already on disk.
const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    jobs: []const ledger.Job,
    cfg: api.Config,
    mode: union(enum) { original, stateless: bool },
    wait_s: u32,
    next: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),

    fn worker(self: *Pool) void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.jobs.len) return;
            if (self.one(self.jobs[i])) {
                _ = self.done.fetchAdd(1, .monotonic);
            } else |err| {
                _ = self.failed.fetchAdd(1, .monotonic);
                std.debug.print("FAILED {s}: {s}\n", .{ self.jobs[i].key, @errorName(err) });
            }
        }
    }

    fn one(self: *Pool, job: ledger.Job) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (self.dir.access(self.io, try std.fmt.allocPrint(a, "{s}-0.png", .{job.key}), .{})) |_| return else |_| {}

        var stateless: StatelessModel = undefined;
        var original: replicate.ReplicateProvider = undefined;
        var model: provider.ImageModelV3 = switch (self.mode) {
            .stateless => |retry| blk: {
                stateless = .{ .cfg = self.cfg, .model_id = job.model, .retry_ambiguous = retry, .prefer_wait_s = self.wait_s };
                break :blk provider.asImageModel(StatelessModel, &stateless);
            },
            .original => blk: {
                original = replicate.createReplicateWithSettings(a, .{
                    .base_url = self.cfg.base_url,
                    .api_key = self.cfg.api_key,
                    .http_client = self.cfg.http,
                });
                switch (original.asProvider().imageModel(job.model)) {
                    .success => |m| break :blk m,
                    .failure => |err| return err,
                    .no_such_model => return error.NoSuchModel,
                }
            },
        };
        const seed = job.input.object.get("seed");
        const result = try ai.generateImage(a, .{
            .model = &model,
            .prompt = api.getString(job.input, "prompt") orelse return error.PromptMissing,
            .seed = if (seed) |s| @intCast(s.integer) else null,
        });
        for (result.images, 0..) |image, n| {
            const decoder = std.base64.standard.Decoder;
            const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(image.base64.?));
            try decoder.decode(bytes, image.base64.?);
            try ledger.writeDurably(a, self.io, self.dir, job.key, n, bytes);
        }
    }
};

test {
    _ = api;
    _ = ledger;
}
