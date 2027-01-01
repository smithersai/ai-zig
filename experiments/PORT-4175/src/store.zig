//! The output file: a header, one status byte per document, then a dense
//! little-endian f32 matrix on a page boundary. It doubles as the journal, so
//! a killed run resumes from it, and it can be mapped as is, for example
//! `numpy.memmap(path, "<f4", "r", header.data_offset, (rows, dim))`.
//!
//! Vectors are written before the statuses that vouch for them. That order
//! survives a killed process. It does not survive power loss: `finish` syncs,
//! but nothing is synced between batches.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("the file format is little-endian");
}

pub const Status = enum(u8) {
    pending = 0,
    done = 1,
    /// The service refused this document on its own, or it is empty or not UTF-8.
    rejected = 2,
    /// Embedded, but the service reports that it cut the text first.
    truncated = 3,
    _,
};

pub const Header = extern struct {
    magic: [8]u8 = "VXEMBED1".*,
    rows: u64,
    /// Identifies corpus bytes, model, task type and dimension.
    fingerprint: u64,
    data_offset: u64,
    dim: u32,
    reserved: u32 = 0,
};

pub const Store = struct {
    io: Io,
    file: Io.File,
    header: Header,
    /// In-memory copy of the status bytes. Workers own disjoint rows.
    status: []Status,

    pub const OpenError = error{ OutputBelongsToOtherInput, OutputInUse, OutputUnusable };

    /// Opens or creates `path`. An existing file must match `fingerprint`.
    pub fn open(io: Io, gpa: std.mem.Allocator, path: []const u8, rows: usize, dim: u32, fingerprint: u64) !Store {
        const file = Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |e| return if (e == error.WouldBlock) error.OutputInUse else e;
        errdefer file.close(io);

        const data_offset = std.mem.alignForward(u64, @sizeOf(Header) + rows, 4096);
        const want: Header = .{ .rows = rows, .fingerprint = fingerprint, .data_offset = data_offset, .dim = dim };
        const size = data_offset + @as(u64, rows) * dim * @sizeOf(f32);

        const status = try gpa.alloc(Status, rows);
        errdefer gpa.free(status);
        @memset(status, .pending);

        const have = try file.length(io);
        if (have == 0) {
            // Size first, header last: a crash in between leaves no valid magic.
            try file.setLength(io, size);
            try file.writePositionalAll(io, std.mem.asBytes(&want), 0);
        } else {
            var got: Header = undefined;
            if (try file.readPositionalAll(io, std.mem.asBytes(&got), 0) != @sizeOf(Header)) return error.OutputUnusable;
            if (!std.mem.eql(u8, &got.magic, &want.magic)) return error.OutputUnusable;
            if (!std.mem.eql(u8, std.mem.asBytes(&got), std.mem.asBytes(&want))) return error.OutputBelongsToOtherInput;
            if (have != size) return error.OutputUnusable;
            if (try file.readPositionalAll(io, std.mem.sliceAsBytes(status), @sizeOf(Header)) != rows) return error.OutputUnusable;
        }
        return .{ .io = io, .file = file, .header = want, .status = status };
    }

    /// Makes the result durable and closes it.
    pub fn finish(s: *Store, gpa: std.mem.Allocator) !void {
        defer {
            s.file.close(s.io);
            gpa.free(s.status);
        }
        try s.file.sync(s.io);
    }

    pub fn close(s: *Store, gpa: std.mem.Allocator) void {
        s.file.close(s.io);
        gpa.free(s.status);
    }

    /// Stores `vectors`, one row per entry of the ascending list `rows`.
    pub fn commit(s: *Store, rows: []const u32, vectors: []const f32, statuses: []const Status) !void {
        const dim = s.header.dim;
        const stride = @as(u64, dim) * @sizeOf(f32);
        var it: Runs = .{ .rows = rows };
        while (it.next()) |run| try s.file.writePositionalAll(
            s.io,
            std.mem.sliceAsBytes(vectors[run.at * dim ..][0 .. run.len * dim]),
            s.header.data_offset + rows[run.at] * stride,
        );
        try s.mark(rows, statuses);
    }

    pub fn mark(s: *Store, rows: []const u32, statuses: []const Status) !void {
        for (rows, statuses) |row, st| s.status[row] = st;
        var it: Runs = .{ .rows = rows };
        while (it.next()) |run| try s.file.writePositionalAll(
            s.io,
            std.mem.sliceAsBytes(statuses[run.at..][0..run.len]),
            @sizeOf(Header) + rows[run.at],
        );
    }
};

/// Splits an ascending row list into consecutive runs.
const Runs = struct {
    rows: []const u32,
    at: usize = 0,

    fn next(it: *Runs) ?struct { at: usize, len: usize } {
        if (it.at == it.rows.len) return null;
        const start = it.at;
        it.at += 1;
        while (it.at < it.rows.len and it.rows[it.at] == it.rows[it.at - 1] + 1) it.at += 1;
        return .{ .at = start, .len = it.at - start };
    }
};

test "commit survives reopen, and mismatched or busy files are refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/out.vx", .{tmp.sub_path});

    var a = try Store.open(io, gpa, path, 5, 2, 7);
    try std.testing.expectError(error.OutputInUse, Store.open(io, gpa, path, 5, 2, 7));
    try a.commit(&.{ 0, 1, 4 }, &.{ 1, 2, 3, 4, 5, 6 }, &.{ .done, .truncated, .done });
    try a.finish(gpa);

    try std.testing.expectError(error.OutputBelongsToOtherInput, Store.open(io, gpa, path, 5, 2, 8));
    var b = try Store.open(io, gpa, path, 5, 2, 7);
    defer b.close(gpa);
    try std.testing.expectEqualSlices(Status, &.{ .done, .truncated, .pending, .pending, .done }, b.status);
    var data: [10]f32 = undefined;
    _ = try b.file.readPositionalAll(io, std.mem.sliceAsBytes(&data), b.header.data_offset);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4, 0, 0, 0, 0, 5, 6 }, &data);
}
