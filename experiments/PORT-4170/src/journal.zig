//! Append-only, checksummed, fsynced record of what has been paid for.
//!
//! One line per event: `<crc32 hex> <json>\n`. A torn final line (power loss or
//! SIGKILL mid-write) is dropped and truncated. Damage anywhere else is an
//! error, because silently skipping a record could cause a second purchase.

const std = @import("std");
const Io = std.Io;

pub const FileRecord = struct {
    path: []const u8,
    bytes: u64,
    sha256: []const u8,
};

pub const Event = enum { intent, rejected, submitted, failed, done };

pub const Record = struct {
    e: Event,
    k: []const u8,
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    status_url: ?[]const u8 = null,
    response_url: ?[]const u8 = null,
    why: ?[]const u8 = null,
    files: ?[]const FileRecord = null,
};

/// Folded state of one job key.
pub const Entry = struct {
    last: Event,
    id: ?[]const u8 = null,
    status_url: ?[]const u8 = null,
    response_url: ?[]const u8 = null,
    why: ?[]const u8 = null,
    files: []const FileRecord = &.{},
};

pub const Journal = struct {
    io: Io,
    file: Io.File,
    end: u64,
    mutex: Io.Mutex = .init,
    /// Owns every string reachable from `entries`.
    arena: std.heap.ArenaAllocator,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    torn_bytes: u64 = 0,

    /// Opens or creates the journal and takes an exclusive advisory lock, so two
    /// processes can never submit the same job from one directory.
    pub fn open(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !Journal {
        const file = dir.createFile(io, path, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.JournalInUse,
            else => return err,
        };
        errdefer file.close(io);

        var self: Journal = .{ .io = io, .file = file, .end = 0, .arena = .init(gpa) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        const len: usize = @intCast(try file.length(io));
        const raw = try a.alloc(u8, len);
        if (try file.readPositionalAll(io, raw, 0) != len) return error.JournalChangedWhileReading;

        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, raw, pos, '\n')) |nl| : (pos = nl + 1) {
            const rec = decode(a, raw[pos..nl]) catch return error.JournalCorrupt;
            try self.fold(rec);
        }
        if (pos != raw.len) {
            self.torn_bytes = raw.len - pos;
            try file.setLength(io, pos);
        }
        self.end = pos;
        return self;
    }

    pub fn deinit(self: *Journal) void {
        self.file.close(self.io);
        self.arena.deinit();
    }

    /// Appends one record. Returns only after fsync when `durable`.
    pub fn append(self: *Journal, rec: Record, durable: bool) !void {
        var out: Io.Writer.Allocating = .init(self.arena.child_allocator);
        defer out.deinit();
        try out.writer.writeAll("00000000 ");
        try std.json.Stringify.value(rec, .{ .emit_null_optional_fields = false }, &out.writer);
        const line = out.written();
        _ = std.fmt.bufPrint(line[0..8], "{x:0>8}", .{std.hash.Crc32.hash(line[9..])}) catch unreachable;
        try out.writer.writeByte('\n');

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        // `end` moves only on success: a failed write is overwritten next time.
        try self.file.writePositionalAll(self.io, out.written(), self.end);
        if (durable) try self.file.sync(self.io);
        self.end += out.written().len;

        // Fold it like a replay would, so a later run in this process agrees.
        const arena = self.arena.allocator();
        const kept = try arena.dupe(u8, out.written()[0 .. out.written().len - 1]);
        try self.fold(decode(arena, kept) catch return error.JournalCorrupt);
    }

    fn fold(self: *Journal, rec: Record) !void {
        const gop = try self.entries.getOrPut(self.arena.allocator(), rec.k);
        if (!gop.found_existing) gop.value_ptr.* = .{ .last = rec.e };
        const entry = gop.value_ptr;
        entry.last = rec.e;
        switch (rec.e) {
            .intent, .rejected => {
                entry.id = null;
                entry.status_url = null;
                entry.response_url = null;
            },
            .submitted => {
                entry.id = rec.id orelse return error.JournalCorrupt;
                entry.status_url = rec.status_url orelse return error.JournalCorrupt;
                entry.response_url = rec.response_url orelse return error.JournalCorrupt;
            },
            .failed => entry.why = rec.why,
            .done => entry.files = rec.files orelse &.{},
        }
    }

    fn decode(a: std.mem.Allocator, line: []const u8) !Record {
        if (line.len < 11 or line[8] != ' ') return error.Malformed;
        const want = try std.fmt.parseInt(u32, line[0..8], 16);
        if (std.hash.Crc32.hash(line[9..]) != want) return error.Malformed;
        return std.json.parseFromSliceLeaky(Record, a, line[9..], .{});
    }
};

const testing = std.testing;

fn seedJournal(dir: Io.Dir) !void {
    var j = try Journal.open(testing.allocator, testing.io, dir, "j");
    defer j.deinit();
    try j.append(.{ .e = .intent, .k = "a" }, true);
    try j.append(.{ .e = .submitted, .k = "a", .id = "r1", .status_url = "s", .response_url = "r" }, true);
    try j.append(.{ .e = .intent, .k = "b" }, true);
}

test "journal replays and folds state" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try seedJournal(tmp.dir);
    var j = try Journal.open(testing.allocator, testing.io, tmp.dir, "j");
    defer j.deinit();
    try testing.expectEqual(Event.submitted, j.entries.get("a").?.last);
    try testing.expectEqualStrings("r1", j.entries.get("a").?.id.?);
    try testing.expectEqual(Event.intent, j.entries.get("b").?.last);
}

test "appends are visible without reopening" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var j = try Journal.open(testing.allocator, testing.io, tmp.dir, "j");
    defer j.deinit();
    try j.append(.{ .e = .intent, .k = "a" }, false);
    try testing.expectEqual(Event.intent, j.entries.get("a").?.last);
    try j.append(.{ .e = .submitted, .k = "a", .id = "r1", .status_url = "s", .response_url = "r" }, false);
    try testing.expectEqualStrings("r1", j.entries.get("a").?.id.?);
}

test "a torn tail is dropped at every possible cut" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try seedJournal(tmp.dir);
    const full = try tmp.dir.readFileAlloc(testing.io, "j", testing.allocator, .unlimited);
    defer testing.allocator.free(full);
    const last_line = std.mem.findScalarLast(u8, full[0 .. full.len - 1], '\n').? + 1;
    for (last_line..full.len) |cut| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "j", .data = full[0..cut] });
        var j = try Journal.open(testing.allocator, testing.io, tmp.dir, "j");
        defer j.deinit();
        try testing.expectEqual(cut - last_line, j.torn_bytes);
        try testing.expect(j.entries.get("b") == null);
        try testing.expectEqual(Event.submitted, j.entries.get("a").?.last);
    }
}

test "damage before the tail is refused, never skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try seedJournal(tmp.dir);
    const full = try tmp.dir.readFileAlloc(testing.io, "j", testing.allocator, .unlimited);
    defer testing.allocator.free(full);
    full[20] ^= 1;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "j", .data = full });
    try testing.expectError(error.JournalCorrupt, Journal.open(testing.allocator, testing.io, tmp.dir, "j"));
}

test "second opener is locked out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var j = try Journal.open(testing.allocator, testing.io, tmp.dir, "j");
    defer j.deinit();
    try testing.expectError(error.JournalInUse, Journal.open(testing.allocator, testing.io, tmp.dir, "j"));
}
