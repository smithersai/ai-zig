const std = @import("std");
const ai = @import("ai");
const index_mod = @import("index.zig");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;
const Hit = index_mod.Hit;

const dims = 1024;
const words = dims / 64;
const top = 10;
const queries = 100;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "wire")) return benchWire(init);
    if (args.len == 5 and std.mem.eql(u8, args[1], "search"))
        return benchSearch(init, try std.fmt.parseInt(usize, args[2], 10), try std.fmt.parseInt(usize, args[3], 10), args[4]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "open")) {
        try benchOpen(init, args[2], true);
        return benchOpen(init, args[2], false);
    }
    std.debug.print("usage: bench wire | search <docs> <rank> <index file> | open <index file>\n", .{});
    std.process.exit(2);
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

const Timing = struct {
    p50: f64,
    p95: f64,
    min: f64,
    fn of(ns: []i96) Timing {
        std.mem.sort(i96, ns, {}, std.sort.asc(i96));
        const ms = struct {
            fn f(v: i96) f64 {
                return @as(f64, @floatFromInt(v)) / 1e6;
            }
        }.f;
        return .{ .p50 = ms(ns[ns.len / 2]), .p95 = ms(ns[ns.len * 95 / 100]), .min = ms(ns[0]) };
    }
    pub fn format(t: Timing, w: *std.Io.Writer) !void {
        try w.print("p50 {d:.3} ms, p95 {d:.3} ms, min {d:.3} ms", .{ t.p50, t.p95, t.min });
    }
};

/// Unit vectors whose variation lives in `rank` latent directions plus a little
/// full-rank noise. `rank == dims` gives isotropic vectors with no structure at all.
const Source = struct {
    rank: usize,
    basis: []f32,
    random: std.Random,

    fn init(gpa: Allocator, rank: usize, random: std.Random) !Source {
        const basis = try gpa.alloc(f32, if (rank == dims) 0 else rank * dims);
        for (basis) |*v| v.* = random.floatNorm(f32);
        return .{ .rank = rank, .basis = basis, .random = random };
    }

    fn latent(self: Source, z: []f32) void {
        for (z) |*v| v.* = self.random.floatNorm(f32);
    }

    fn project(self: Source, z: []const f32, out: *[dims]f32) void {
        if (self.rank == dims) {
            @memcpy(out, z);
        } else {
            const noise = 0.1 * @sqrt(@as(f32, @floatFromInt(self.rank)));
            for (out) |*v| v.* = noise * (self.random.float(f32) - 0.5);
            for (z, 0..) |c, r| {
                for (out, self.basis[r * dims ..][0..dims]) |*v, b| v.* += c * b;
            }
        }
        var sum: f32 = 0;
        for (out) |v| sum += v * v;
        const scale = 1 / @sqrt(sum);
        for (out) |*v| v.* *= scale;
    }
};

fn quantize(v: f32) i8 {
    return @round(std.math.clamp(v * (32 * 32), -127, 127));
}

fn dotFloat(a: []const f32, b: []const f32) f32 {
    const V = @Vector(16, f32);
    var sums: [4]V = @splat(@splat(0));
    var i: usize = 0;
    while (i < a.len) : (i += 64) {
        inline for (0..4) |l| {
            const x: V = a[i + l * 16 ..][0..16].*;
            const y: V = b[i + l * 16 ..][0..16].*;
            sums[l] += x * y;
        }
    }
    return @reduce(.Add, sums[0] + sums[1] + sums[2] + sums[3]);
}

const Best = struct {
    hits: [top]Hit = @splat(.{ .id = std.math.maxInt(u32), .score = -std.math.inf(f32) }),
    fn offer(self: *Best, h: Hit) void {
        if (!index_mod.hitLess({}, h, self.hits[top - 1])) return;
        var i: usize = top - 1;
        while (i > 0 and index_mod.hitLess({}, h, self.hits[i - 1])) : (i -= 1) self.hits[i] = self.hits[i - 1];
        self.hits[i] = h;
    }
};

fn recall(got: []const Hit, truth: Best) f64 {
    var found: usize = 0;
    for (got) |g| {
        for (truth.hits) |t| found += @intFromBool(g.id == t.id);
    }
    return @as(f64, @floatFromInt(found)) / top;
}

fn benchSearch(init: std.process.Init, n: usize, rank: usize, path: []const u8) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    var prng: std.Random.DefaultPrng = .init(4149);
    const source: Source = try .init(gpa, rank, prng.random());

    // Queries are correlated with real documents (cosine about 0.8), not copies of them.
    const picks = try gpa.alloc(usize, queries);
    for (picks) |*p| p.* = prng.random().uintLessThan(usize, n);
    const query_latents = try gpa.alloc(f32, queries * rank);
    const chunk = 1024;
    const floats = try gpa.alloc(f32, chunk * dims);
    const int8 = try gpa.alloc(i8, chunk * dims);
    const bits = try gpa.alloc(u64, chunk * words);
    const inv = try gpa.alloc(f32, chunk);
    const z = try gpa.alloc(f32, rank);

    // Two passes over the same stream: first find the picked documents' latents.
    const saved = prng;
    for (0..n) |i| {
        source.latent(z);
        source.project(z, floats[0..dims]);
        for (picks, 0..) |p, q| if (p == i) @memcpy(query_latents[q * rank ..][0..rank], z);
    }
    const qf = try gpa.alloc([dims]f32, queries);
    const qb = try gpa.alloc([words]u64, queries);
    for (qf, qb, 0..) |*f, *b, q| {
        source.latent(z);
        for (z, query_latents[q * rank ..][0..rank]) |*v, d| v.* = 0.8 * d + 0.6 * v.*;
        source.project(z, f);
        index_mod.packSigns(f, b);
    }
    prng = saved;

    const small: usize = @min(n, 50_000);
    const base32 = try gpa.alloc(f32, small * dims);
    const base64_ = try gpa.alloc(f64, small * dims);
    const truth = try gpa.alloc(Best, queries);
    const truth_small = try gpa.alloc(Best, queries);
    @memset(truth, .{});
    var writer: index_mod.Writer = try .create(io, path, n, dims);
    var at: usize = 0;
    while (at < n) {
        const m: usize = @min(chunk, n - at);
        for (0..m) |i| {
            source.latent(z);
            const row = floats[i * dims ..][0..dims];
            source.project(z, row);
            for (int8[i * dims ..][0..dims], row) |*q, v| q.* = quantize(v);
            index_mod.packSigns(row, bits[i * words ..][0..words]);
            inv[i] = index_mod.inverseNorm(int8[i * dims ..][0..dims]);
            const id = at + i;
            if (id == small) @memcpy(truth_small, truth);
            if (id < small) {
                @memcpy(base32[id * dims ..][0..dims], row);
                for (base64_[id * dims ..][0..dims], row) |*d, v| d.* = v;
            }
            for (truth, qf) |*t, *q| t.offer(.{ .id = @intCast(id), .score = dotFloat(row, q) });
        }
        try writer.put(at, bits[0 .. m * words], int8[0 .. m * dims], inv[0..m]);
        at += m;
    }
    if (n == small) @memcpy(truth_small, truth);
    try writer.commit();
    writer.close();

    std.debug.print("docs {d}, latent rank {d}, dims {d}, {d} queries, one thread\n", .{ n, rank, dims, queries });
    var mapped: index_mod.Mapped = try .open(io, path);
    defer mapped.close();
    const full = mapped.index;
    var head = full;
    head.count = small;
    var scratch: index_mod.Index.Scratch = try .init(gpa, n);

    // Same documents and queries for all three.
    var ns: [queries]i96 = undefined;
    for (&ns, 0..) |*t, q| {
        const q64 = try gpa.alloc(f64, dims);
        for (q64, qf[q]) |*d, v| d.* = v;
        if (q >= 10) break;
        const start = nowNs(io);
        var best: Best = .{};
        for (0..small) |i| best.offer(.{ .id = @intCast(i), .score = @floatCast(ai.cosineSimilarity(q64, base64_[i * dims ..][0..dims])) });
        t.* = nowNs(io) - start;
        std.mem.doNotOptimizeAway(best);
    }
    std.debug.print("  {d} docs, ai.cosineSimilarity f64 loop: {f}\n", .{ small, Timing.of(ns[0..10]) });
    for (&ns, 0..) |*t, q| {
        const start = nowNs(io);
        var best: Best = .{};
        for (0..small) |i| best.offer(.{ .id = @intCast(i), .score = dotFloat(base32[i * dims ..][0..dims], &qf[q]) });
        t.* = nowNs(io) - start;
        if (recall(&best.hits, truth_small[q]) != 1) return error.BaselineDisagreesWithTruth;
    }
    std.debug.print("  {d} docs, SIMD f32 exact scan:          {f}\n", .{ small, Timing.of(&ns) });

    for ([_]struct { index_mod.Index, []Best }{ .{ head, truth_small }, .{ full, truth } }) |case| {
        const index, const expected = case;
        for ([_]usize{ top, 100, 400, 1600, 6400 }) |oversample| {
            var total: f64 = 0;
            var worst: f64 = 1;
            for (0..2) |pass| {
                total = 0;
                worst = 1;
                for (&ns, 0..) |*t, q| {
                    var out: [top]Hit = undefined;
                    const start = nowNs(io);
                    const got = try index.search(&qb[q], &qf[q], oversample, &scratch, &out);
                    t.* = nowNs(io) - start;
                    const r = recall(got, expected[q]);
                    total += r;
                    worst = @min(worst, r);
                }
                if (pass == 0) continue; // first pass faults the mapping in
            }
            std.debug.print("  {d} docs, two-stage oversample {d: >4}: recall@10 {d:.3} (worst {d:.1}); {f}\n", .{ index.count, oversample, total / queries, worst, Timing.of(&ns) });
        }
        if (n == small) break;
    }

    // Negative control: rescoring rows that do not belong to the scanned bits must destroy recall.
    var wrong = full;
    wrong.bits = full.bits[words..];
    wrong.count = n - 1;
    var total: f64 = 0;
    for (0..queries) |q| {
        var out: [top]Hit = undefined;
        total += recall(try wrong.search(&qb[q], &qf[q], 400, &scratch, &out), truth[q]);
    }
    std.debug.print("  control, bits shifted one row, oversample 400: recall@10 {d:.3}\n", .{total / queries});
    std.debug.print("  bytes per doc: f64 {d}, f32 {d}, scanned {d}, scanned + rescoring {d}\n", .{ dims * 8, dims * 4, dims / 8 + 4, dims / 8 + 4 + dims });
}

fn benchOpen(init: std.process.Init, path: []const u8, evict: bool) !void {
    const gpa = init.gpa;
    const io = init.io;
    if (evict) {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        if (std.os.linux.fadvise(file.handle, 0, 0, std.os.linux.POSIX_FADV.DONTNEED) != 0) return error.EvictFailed;
    }
    const start = nowNs(io);
    var mapped: index_mod.Mapped = try .open(io, path);
    defer mapped.close();
    const opened = nowNs(io);
    const index = mapped.index;
    var scratch: index_mod.Index.Scratch = try .init(gpa, index.count);
    defer scratch.deinit(gpa);
    var out: [top]Hit = undefined;
    var q: [dims]f32 = undefined;
    var b: [words]u64 = undefined;
    var first: i96 = 0;
    for (0..50) |i| {
        // Query with stored rows so the correct first answer is known.
        const id = i * (index.count / 50);
        var buffer: [index_mod.max_dims]i8 = undefined;
        for (&q, try index.row(id, &buffer)) |*f, v| f.* = @floatFromInt(v);
        @memcpy(&b, index.bits[id * words ..][0..words]);
        const got = try index.search(&b, &q, 400, &scratch, &out);
        if (got[0].id != id) return error.WrongAnswer;
        if (i == 0) first = nowNs(io);
    }
    const ms = struct {
        fn f(v: i96) f64 {
            return @as(f64, @floatFromInt(v)) / 1e6;
        }
    }.f;
    std.debug.print("{d} docs, {s}: open {d:.3} ms, open to first answer {d:.3} ms, peak resident after 50 queries {d} MB (f32 vectors alone: {d} MB)\n", .{
        index.count, if (evict) "evicted from page cache" else "cached", ms(opened - start), ms(first - start), @divTrunc(std.posix.getrusage(std.posix.rusage.SELF).maxrss, 1024), index.count * dims * 4 >> 20,
    });
}

fn benchWire(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const n = 96;
    var prng: std.Random.DefaultPrng = .init(1);
    const source: Source = try .init(gpa, dims, prng.random());
    const rows = try gpa.alloc([dims]f32, n);
    const z = try gpa.alloc(f32, dims);
    for (rows) |*r| {
        source.latent(z);
        source.project(z, r);
    }
    const quantized = try gpa.alloc([dims]i32, n);
    const packed_ = try gpa.alloc([dims / 8]u32, n);
    for (rows, quantized, packed_) |*r, *q, *p| {
        for (r, q) |v, *o| o.* = quantize(v);
        var w: [words]u64 = undefined;
        index_mod.packSigns(r, &w);
        for (std.mem.sliceAsBytes(&w), p) |v, *o| o.* = v;
    }
    var float_json: std.Io.Writer.Allocating = .init(gpa);
    // Eight decimals is the precision Cohere's documented examples show.
    try float_json.writer.writeAll("{\"id\":\"x\",\"embeddings\":{\"float\":[");
    for (rows, 0..) |r, i| {
        if (i > 0) try float_json.writer.writeByte(',');
        for (r, 0..) |v, j| try float_json.writer.print("{c}{d:.8}", .{ @as(u8, if (j == 0) '[' else ','), v });
        try float_json.writer.writeByte(']');
    }
    try float_json.writer.writeAll("]}}");
    var compact_json: std.Io.Writer.Allocating = .init(gpa);
    try std.json.Stringify.value(.{ .id = "x", .embeddings = .{ .ubinary = packed_, .int8 = quantized } }, .{}, &compact_json.writer);

    var ns: [200]i96 = undefined;
    const Body = struct { embeddings: struct { float: []const []const f32 } };
    for (&ns) |*t| {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const start = nowNs(io);
        const body = try std.json.parseFromSliceLeaky(Body, arena.allocator(), float_json.written(), .{ .ignore_unknown_fields = true });
        t.* = nowNs(io) - start;
        if (body.embeddings.float.len != n or @abs(body.embeddings.float[95][1023] - rows[95][1023]) > 1e-6) return error.WrongDecode;
    }
    std.debug.print("96 texts, float JSON:          {d} bytes, typed std.json decode {f}\n", .{ float_json.written().len, Timing.of(&ns) });
    const bits = try gpa.alloc(u64, n * words);
    const int8 = try gpa.alloc(i8, n * dims);
    for (&ns) |*t| {
        const start = nowNs(io);
        try wire.decodeDocuments(gpa, compact_json.written(), dims, bits, int8);
        t.* = nowNs(io) - start;
    }
    for (rows, 0..) |*r, i| {
        var w: [words]u64 = undefined;
        index_mod.packSigns(r, &w);
        if (!std.mem.eql(u64, &w, bits[i * words ..][0..words])) return error.WrongDecode;
        for (r, int8[i * dims ..][0..dims]) |v, q| if (quantize(v) != q) return error.WrongDecode;
    }
    std.debug.print("96 texts, ubinary + int8 JSON: {d} bytes, in-place decode     {f}\n", .{ compact_json.written().len, Timing.of(&ns) });
}
