//! Two-stage in-process vector index for Cohere's compressed embedding types.
//!
//! Stage 1 scans one sign bit per dimension (`ubinary`) with Hamming distance.
//! Stage 2 rescores the survivors with `int8` document vectors against the
//! full-precision query. A saved index opens by mapping the sign bits; `int8` rows
//! stay on disk and only the ones that survive stage 1 are read.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Hit = struct { id: u32, score: f32 };

pub fn hitLess(_: void, a: Hit, b: Hit) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.id < b.id;
}

const magic = "CO2STG01".*;
const header_len = 4096;

const Header = extern struct {
    magic: [8]u8,
    count: u64 align(8),
    dims: u32,
    reserved: u32 = 0,
};

const Layout = struct {
    bits: usize,
    inv_norm: usize,
    int8: usize,
    total: usize,

    fn of(count: usize, dims: usize) error{Overflow}!Layout {
        const m = std.math;
        const bits_len = try m.mul(usize, count, dims / 8);
        const norm_at = try m.add(usize, header_len, bits_len);
        const norm_end = try m.add(usize, norm_at, try m.mul(usize, count, 4));
        const int8_at = std.mem.alignForward(usize, norm_end, 4096);
        const total = try m.add(usize, int8_at, try m.mul(usize, count, dims));
        return .{ .bits = header_len, .inv_norm = norm_at, .int8 = int8_at, .total = total };
    }
};

/// Borrowed view. Valid while its `Builder` or `Mapped` owner is alive and unmodified.
pub const Index = struct {
    dims: usize,
    count: usize,
    bits: []const u64,
    inv_norm: []const f32,
    int8: Rows,

    pub const Rows = union(enum) {
        memory: []const i8,
        file: struct { io: std.Io, file: std.Io.File, offset: u64 },
    };

    /// The stored `int8` row, either borrowed from memory or read into `buffer`.
    pub fn row(self: Index, id: usize, buffer: *[max_dims]i8) ![]const i8 {
        switch (self.int8) {
            .memory => |rows| return rows[id * self.dims ..][0..self.dims],
            .file => |f| {
                const out = buffer[0..self.dims];
                const n = try f.file.readPositionalAll(f.io, std.mem.sliceAsBytes(out), f.offset + id * self.dims);
                return if (n == self.dims) out else error.CorruptIndex;
            },
        }
    }

    /// Reusable per-thread working memory. Caller owns it.
    pub const Scratch = struct {
        distances: []u16,
        candidates: []Hit,

        pub fn init(gpa: Allocator, count: usize) !Scratch {
            const distances = try gpa.alloc(u16, count);
            errdefer gpa.free(distances);
            return .{ .distances = distances, .candidates = try gpa.alloc(Hit, count) };
        }
        pub fn deinit(s: *Scratch, gpa: Allocator) void {
            gpa.free(s.distances);
            gpa.free(s.candidates);
        }
    };

    /// Writes the best hits into `out` and returns the filled prefix.
    /// At least `min(oversample, count)` rows are rescored; every row tied at the
    /// cutoff distance is included, so results do not depend on insertion order.
    pub fn search(
        self: Index,
        query_bits: []const u64,
        query: []const f32,
        oversample: usize,
        scratch: *Scratch,
        out: []Hit,
    ) ![]Hit {
        if (query.len != self.dims or query_bits.len != self.dims / 64) return error.DimensionMismatch;
        if (scratch.distances.len < self.count) return error.ScratchTooSmall;
        if (self.count == 0 or out.len == 0) return out[0..0];

        const distances = scratch.distances[0..self.count];
        switch (query_bits.len) {
            inline 4, 8, 16, 24 => |words| scan(words, self.bits, query_bits, distances),
            else => scanAny(self.bits, query_bits, distances),
        }

        // Counting selection: distances are bounded by `dims`, so the cutoff is exact and O(n).
        var histogram: [max_dims + 1]u32 = @splat(0);
        for (distances) |d| histogram[d] += 1;
        const want = @min(@max(oversample, out.len), self.count);
        var cutoff: usize = 0;
        var seen: usize = histogram[0];
        while (seen < want) {
            cutoff += 1;
            seen += histogram[cutoff];
        }

        const candidates = scratch.candidates[0..seen];
        var n: usize = 0;
        var buffer: [max_dims]i8 = undefined;
        for (distances, 0..) |d, i| {
            if (d <= cutoff) {
                const score = dot(try self.row(i, &buffer), query) * self.inv_norm[i];
                candidates[n] = .{ .id = @intCast(i), .score = score };
                n += 1;
            }
        }
        std.mem.sort(Hit, candidates, {}, hitLess);
        const k = @min(out.len, n);
        @memcpy(out[0..k], candidates[0..k]);
        return out[0..k];
    }
};

pub const max_dims = 1536;

pub fn validDims(dims: usize) bool {
    return dims != 0 and dims % 64 == 0 and dims <= max_dims;
}

fn scan(comptime words: usize, bits: []const u64, q: []const u64, out: []u16) void {
    const V = @Vector(words, u64);
    const query: V = q[0..words].*;
    for (out, 0..) |*d, i| {
        const row: V = bits[i * words ..][0..words].*;
        d.* = @intCast(@reduce(.Add, @as(V, @popCount(row ^ query))));
    }
}

fn scanAny(bits: []const u64, q: []const u64, out: []u16) void {
    for (out, 0..) |*d, i| {
        var sum: u16 = 0;
        for (bits[i * q.len ..][0..q.len], q) |a, b| sum += @popCount(a ^ b);
        d.* = sum;
    }
}

fn dot(row: []const i8, q: []const f32) f32 {
    const V = @Vector(16, f32);
    var sums: [4]V = @splat(@splat(0));
    var i: usize = 0;
    while (i < row.len) : (i += 64) {
        inline for (0..4) |lane| {
            const r: @Vector(16, i8) = row[i + lane * 16 ..][0..16].*;
            const v: V = q[i + lane * 16 ..][0..16].*;
            const wide: V = @floatFromInt(@as(@Vector(16, i32), r));
            sums[lane] += wide * v;
        }
    }
    return @reduce(.Add, sums[0] + sums[1] + sums[2] + sums[3]);
}

/// Zero for a zero vector, so such rows score 0 instead of NaN.
pub fn inverseNorm(row: []const i8) f32 {
    var sum: i64 = 0;
    for (row) |v| sum += @as(i64, v) * v;
    return if (sum == 0) 0 else 1.0 / @sqrt(@as(f32, @floatFromInt(sum)));
}

/// Growable, caller-owned index.
pub const Builder = struct {
    dims: usize,
    bits: std.ArrayList(u64) = .empty,
    int8: std.ArrayList(i8) = .empty,
    inv_norm: std.ArrayList(f32) = .empty,

    pub fn init(dims: usize) error{UnsupportedDimensions}!Builder {
        if (!validDims(dims)) return error.UnsupportedDimensions;
        return .{ .dims = dims };
    }

    pub fn deinit(self: *Builder, gpa: Allocator) void {
        self.bits.deinit(gpa);
        self.int8.deinit(gpa);
        self.inv_norm.deinit(gpa);
    }

    pub const Slots = struct { bits: []u64, int8: []i8 };

    /// Space for `n` rows past the end. Rows become searchable only after `commit`,
    /// so a failed decode leaves the index unchanged.
    pub fn reserve(self: *Builder, gpa: Allocator, n: usize) !Slots {
        try self.bits.ensureUnusedCapacity(gpa, n * self.dims / 64);
        try self.int8.ensureUnusedCapacity(gpa, n * self.dims);
        try self.inv_norm.ensureUnusedCapacity(gpa, n);
        return .{
            .bits = self.bits.unusedCapacitySlice()[0 .. n * self.dims / 64],
            .int8 = self.int8.unusedCapacitySlice()[0 .. n * self.dims],
        };
    }

    pub fn commit(self: *Builder, n: usize) void {
        self.bits.items.len += n * self.dims / 64;
        const start = self.int8.items.len;
        self.int8.items.len += n * self.dims;
        for (0..n) |i| {
            self.inv_norm.appendAssumeCapacity(inverseNorm(self.int8.items[start + i * self.dims ..][0..self.dims]));
        }
    }

    pub fn view(self: *const Builder) Index {
        return .{
            .dims = self.dims,
            .count = self.inv_norm.items.len,
            .bits = self.bits.items,
            .inv_norm = self.inv_norm.items,
            .int8 = .{ .memory = self.int8.items },
        };
    }

    pub fn save(self: *const Builder, io: std.Io, path: []const u8) !void {
        var w: Writer = try .create(io, path, self.inv_norm.items.len, self.dims);
        defer w.close();
        try w.put(0, self.bits.items, self.int8.items, self.inv_norm.items);
        try w.commit();
    }
};

/// Writes an index of known size without holding it in memory.
pub const Writer = struct {
    io: std.Io,
    file: std.Io.File,
    layout: Layout,
    count: usize,
    dims: usize,

    pub fn create(io: std.Io, path: []const u8, count: usize, dims: usize) !Writer {
        if (!validDims(dims)) return error.UnsupportedDimensions;
        const layout: Layout = try .of(count, dims);
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        errdefer file.close(io);
        try file.setLength(io, layout.total);
        return .{ .io = io, .file = file, .layout = layout, .count = count, .dims = dims };
    }

    pub fn put(self: *Writer, first: usize, bits: []const u64, int8: []const i8, inv_norm: []const f32) !void {
        std.debug.assert(first + inv_norm.len <= self.count);
        try self.file.writePositionalAll(self.io, std.mem.sliceAsBytes(bits), self.layout.bits + first * self.dims / 8);
        try self.file.writePositionalAll(self.io, std.mem.sliceAsBytes(inv_norm), self.layout.inv_norm + first * 4);
        try self.file.writePositionalAll(self.io, std.mem.sliceAsBytes(int8), self.layout.int8 + first * self.dims);
    }

    /// The header goes last: an interrupted write leaves a file that `Mapped.open` rejects.
    pub fn commit(self: *Writer) !void {
        try self.file.sync(self.io);
        const header: Header = .{ .magic = magic, .count = self.count, .dims = @intCast(self.dims) };
        try self.file.writePositionalAll(self.io, std.mem.asBytes(&header), 0);
        try self.file.sync(self.io);
    }

    pub fn close(self: *Writer) void {
        self.file.close(self.io);
    }
};

/// Read-only index backed by a file: sign bits are mapped, `int8` rows are read on demand.
pub const Mapped = struct {
    io: std.Io,
    file: std.Io.File,
    map: std.Io.File.MemoryMap,
    index: Index,

    pub fn open(io: std.Io, path: []const u8) !Mapped {
        if (@import("builtin").cpu.arch.endian() != .little) return error.UnsupportedEndian;
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        const len = try file.length(io);
        if (len < header_len) return error.CorruptIndex;
        var header: Header = undefined;
        if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(Header)) return error.CorruptIndex;
        if (!std.mem.eql(u8, &header.magic, &magic) or !validDims(header.dims)) return error.CorruptIndex;
        if (header.count > std.math.maxInt(u32)) return error.CorruptIndex;
        const count: usize = @intCast(header.count);
        const layout = Layout.of(count, header.dims) catch return error.CorruptIndex;
        if (layout.total != len) return error.CorruptIndex;
        const map = try file.createMemoryMap(io, .{
            .len = layout.int8,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        const m = map.memory;
        return .{ .io = io, .file = file, .map = map, .index = .{
            .dims = header.dims,
            .count = count,
            .bits = @alignCast(std.mem.bytesAsSlice(u64, m[layout.bits..layout.inv_norm])),
            .inv_norm = @alignCast(std.mem.bytesAsSlice(f32, m[layout.inv_norm..][0 .. count * 4])),
            .int8 = .{ .file = .{ .io = io, .file = file, .offset = layout.int8 } },
        } };
    }

    pub fn close(self: *Mapped) void {
        self.map.destroy(self.io);
        self.file.close(self.io);
    }
};

/// Packs signs most-significant-bit first, the order numpy's `packbits` uses.
pub fn packSigns(values: []const f32, out: []u64) void {
    const bytes = std.mem.sliceAsBytes(out);
    @memset(bytes, 0);
    for (values, 0..) |v, i| {
        if (v > 0) bytes[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    }
}

const testing = std.testing;

fn testFill(b: *Builder, gpa: Allocator, n: usize, random: std.Random, floats: []f32) !void {
    const slots = try b.reserve(gpa, n);
    for (0..n) |i| {
        const row = floats[i * b.dims ..][0..b.dims];
        for (row, 0..) |*v, j| {
            v.* = random.floatNorm(f32);
            slots.int8[i * b.dims + j] = @trunc(std.math.clamp(v.* * 32, -127, 127));
        }
        packSigns(row, slots.bits[i * b.dims / 64 ..][0 .. b.dims / 64]);
    }
    b.commit(n);
}

test "full oversample equals an int8 brute force; every width; mapped equals memory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var prng: std.Random.DefaultPrng = .init(7);
    inline for (.{ 64, 256, 512, 1024, 1536 }) |dims| {
        var b: Builder = try .init(dims);
        defer b.deinit(gpa);
        const floats = try gpa.alloc(f32, 300 * dims);
        defer gpa.free(floats);
        try testFill(&b, gpa, 300, prng.random(), floats);
        const index = b.view();
        var scratch: Index.Scratch = try .init(gpa, 300);
        defer scratch.deinit(gpa);
        const q = floats[17 * dims ..][0..dims];
        var qb: [dims / 64]u64 = undefined;
        packSigns(q, &qb);

        var expected: [300]Hit = undefined;
        for (&expected, 0..) |*e, i| {
            var s: f64 = 0;
            for (b.int8.items[i * dims ..][0..dims], q) |a, x| s += @as(f64, @floatFromInt(a)) * x;
            e.* = .{ .id = @intCast(i), .score = @floatCast(s * index.inv_norm[i]) };
        }
        std.mem.sort(Hit, &expected, {}, hitLess);
        var out: [10]Hit = undefined;
        const got = try index.search(&qb, q, 300, &scratch, &out);
        try testing.expectEqual(@as(u32, 17), got[0].id);
        for (got, expected[0..10]) |a, e| {
            try testing.expectEqual(e.id, a.id);
            try testing.expectApproxEqAbs(e.score, a.score, 1e-3);
        }

        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/i.bin", .{tmp.sub_path});
        try b.save(io, path);
        var mapped: Mapped = try .open(io, path);
        defer mapped.close();
        var out2: [10]Hit = undefined;
        const again = try mapped.index.search(&qb, q, 300, &scratch, &out2);
        try testing.expectEqualSlices(Hit, got, again);
    }
}

test "scan widths agree with the scalar reference" {
    var prng: std.Random.DefaultPrng = .init(3);
    var rows: [24 * 40]u64 = undefined;
    for (&rows) |*r| r.* = prng.random().int(u64);
    inline for (.{ 4, 8, 16, 24 }) |words| {
        var a: [40]u16 = undefined;
        var b: [40]u16 = undefined;
        scan(words, rows[0 .. words * 40], rows[5 * words ..][0..words], &a);
        scanAny(rows[0 .. words * 40], rows[5 * words ..][0..words], &b);
        try testing.expectEqualSlices(u16, &b, &a);
        try testing.expectEqual(@as(u16, 0), a[5]);
    }
}

test "truncated, foreign and uncommitted files are rejected" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/i.bin", .{tmp.sub_path});
    var w: Writer = try .create(io, path, 3, 64);
    try testing.expectError(error.CorruptIndex, Mapped.open(io, path)); // header not written yet
    try w.commit();
    var ok: Mapped = try .open(io, path);
    ok.close();
    try w.file.setLength(io, w.layout.total - 1);
    try testing.expectError(error.CorruptIndex, Mapped.open(io, path));
    try w.file.setLength(io, 10);
    try testing.expectError(error.CorruptIndex, Mapped.open(io, path));
    w.close();
}

test "empty index, zero vector and wrong query size" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnsupportedDimensions, Builder.init(100));
    var b: Builder = try .init(64);
    defer b.deinit(gpa);
    var scratch: Index.Scratch = try .init(gpa, 1);
    defer scratch.deinit(gpa);
    const q: [64]f32 = @splat(1);
    var out: [3]Hit = undefined;
    try testing.expectEqual(0, (try b.view().search(&.{0}, &q, 10, &scratch, &out)).len);
    const slots = try b.reserve(gpa, 1);
    @memset(slots.bits, 0);
    @memset(slots.int8, 0);
    b.commit(1);
    const hits = try b.view().search(&.{0}, &q, 10, &scratch, &out);
    try testing.expectEqual(@as(f32, 0), hits[0].score);
    try testing.expectError(error.DimensionMismatch, b.view().search(&.{0}, q[0..63], 10, &scratch, &out));
}
