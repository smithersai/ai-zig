const std = @import("std");

/// Request-scoped arena for allocations that live for a single API call.
/// All allocations made with this arena are freed when the request completes.
/// This is ideal for temporary buffers, parsed JSON, and intermediate data.
pub const RequestArena = struct {
    arena: std.heap.ArenaAllocator,

    const Self = @This();

    /// Initialize a new request arena with the given backing allocator
    pub fn init(backing_allocator: std.mem.Allocator) Self {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing_allocator),
        };
    }

    /// Get the allocator for this arena
    pub fn allocator(self: *Self) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Reset the arena for reuse (e.g., in connection pools).
    /// This keeps the allocated capacity but marks all memory as free.
    pub fn reset(self: *Self) void {
        _ = self.arena.reset(.retain_capacity);
    }

    /// Free all memory and deinitialize the arena
    pub fn deinit(self: *Self) void {
        self.arena.deinit();
    }

    /// Duplicate a slice of items into the arena
    pub fn dupe(self: *Self, comptime T: type, data: []const T) ![]T {
        return self.allocator().dupe(T, data);
    }

    /// Duplicate a null-terminated string into the arena
    pub fn dupeZ(self: *Self, data: []const u8) ![:0]u8 {
        return self.allocator().dupeSentinel(u8, data, 0);
    }
};

/// Response arena for user-owned data that outlives the request.
/// Use this to allocate data that will be returned to the user.
/// The user is responsible for calling deinit when they're done with the data.
pub const ResponseArena = struct {
    arena: std.heap.ArenaAllocator,

    const Self = @This();

    /// Initialize a new response arena with the given backing allocator
    pub fn init(backing_allocator: std.mem.Allocator) Self {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing_allocator),
        };
    }

    /// Get the allocator for this arena
    pub fn allocator(self: *Self) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Free all memory and deinitialize the arena
    pub fn deinit(self: *Self) void {
        self.arena.deinit();
    }

    /// Duplicate data from a request arena to this response arena for user ownership.
    /// This is the primary mechanism for transferring ownership of data to the user.
    pub fn dupe(self: *Self, comptime T: type, data: []const T) ![]T {
        return self.allocator().dupe(T, data);
    }

    /// Duplicate a null-terminated string for user ownership
    pub fn dupeZ(self: *Self, data: []const u8) ![:0]u8 {
        return self.allocator().dupeSentinel(u8, data, 0);
    }

    /// Create a single item in the response arena
    pub fn create(self: *Self, comptime T: type) !*T {
        return self.allocator().create(T);
    }
};

/// Streaming arena that manages multiple streaming chunk allocations.
/// Each chunk can be allocated and freed independently while maintaining
/// efficient memory usage for streaming operations.
pub const StreamingArena = struct {
    /// Allocator handles point at the arenas, so their addresses must survive list growth.
    chunk_arenas: std.ArrayListUnmanaged(*std.heap.ArenaAllocator),
    /// The backing allocator for creating new arenas
    backing_allocator: std.mem.Allocator,
    /// Absolute index of the first slot after releasing a prefix.
    first_chunk: usize = 0,
    /// Index of the current chunk being written to
    current_chunk: usize,

    const Self = @This();

    /// Initialize a new streaming arena
    pub fn init(backing_allocator: std.mem.Allocator) Self {
        return .{
            .chunk_arenas = .empty,
            .backing_allocator = backing_allocator,
            .current_chunk = 0,
        };
    }

    /// Get an allocator for the current chunk.
    /// Creates a new chunk arena if needed.
    pub fn chunkAllocator(self: *Self) !std.mem.Allocator {
        const index = self.current_chunk - self.first_chunk;
        while (index >= self.chunk_arenas.items.len) {
            try self.chunk_arenas.ensureUnusedCapacity(self.backing_allocator, 1);
            const arena = try self.backing_allocator.create(std.heap.ArenaAllocator);
            arena.* = std.heap.ArenaAllocator.init(self.backing_allocator);
            self.chunk_arenas.appendAssumeCapacity(arena);
        }
        return self.chunk_arenas.items[index].allocator();
    }

    /// Advance to the next chunk.
    /// Previous chunk data remains valid until explicitly released.
    pub fn nextChunk(self: *Self) void {
        self.current_chunk += 1;
    }

    /// Release all chunks below the absolute index. Handles to released chunks
    /// become invalid. The storage for unreleased chunks does not move.
    pub fn releaseProcessedChunks(self: *Self, up_to: usize) void {
        if (up_to <= self.first_chunk) return;
        const chunks = self.chunk_arenas.items;
        const count = @min(up_to - self.first_chunk, chunks.len);
        for (chunks[0..count]) |arena| {
            arena.deinit();
            self.backing_allocator.destroy(arena);
        }
        const live = chunks[count..];
        std.mem.copyForwards(*std.heap.ArenaAllocator, chunks[0..live.len], live);
        self.chunk_arenas.items.len = live.len;
        // Releasing the current chunk does not advance the writer.
        self.first_chunk = @min(up_to, self.current_chunk);
    }

    /// Get the number of currently allocated chunks.
    pub fn chunkCount(self: Self) usize {
        return self.chunk_arenas.items.len;
    }

    /// Free all memory and deinitialize the streaming arena
    pub fn deinit(self: *Self) void {
        self.releaseProcessedChunks(std.math.maxInt(usize));
        self.chunk_arenas.deinit(self.backing_allocator);
    }

    /// Duplicate data into the current chunk
    pub fn dupe(self: *Self, comptime T: type, data: []const T) ![]T {
        const alloc = try self.chunkAllocator();
        return alloc.dupe(T, data);
    }
};

/// A scoped arena that automatically deinits when it goes out of scope.
/// Useful for RAII-style resource management.
pub fn ScopedArena(comptime ArenaType: type) type {
    return struct {
        arena: ArenaType,

        const Self = @This();

        pub fn init(backing_allocator: std.mem.Allocator) Self {
            return .{
                .arena = ArenaType.init(backing_allocator),
            };
        }

        pub fn allocator(self: *Self) std.mem.Allocator {
            return self.arena.allocator();
        }

        /// Automatically called when the scoped arena goes out of scope
        pub fn deinit(self: *Self) void {
            self.arena.deinit();
        }
    };
}

/// Convenience type for a scoped request arena
pub const ScopedRequestArena = ScopedArena(RequestArena);

/// Convenience type for a scoped response arena
pub const ScopedResponseArena = ScopedArena(ResponseArena);

test "RequestArena basic usage" {
    const backing = std.testing.allocator;

    var arena = RequestArena.init(backing);
    defer arena.deinit();

    const data = try arena.dupe(u8, "hello world");
    try std.testing.expectEqualStrings("hello world", data);

    // Reset and reuse
    arena.reset();

    const data2 = try arena.dupe(u8, "goodbye");
    try std.testing.expectEqualStrings("goodbye", data2);
}

test "ResponseArena data transfer" {
    const backing = std.testing.allocator;

    var request_arena = RequestArena.init(backing);
    defer request_arena.deinit();

    var response_arena = ResponseArena.init(backing);
    defer response_arena.deinit();

    // Allocate in request arena
    const temp_data = try request_arena.dupe(u8, "temporary data");

    // Transfer to response arena for user ownership
    const user_data = try response_arena.dupe(u8, temp_data);

    try std.testing.expectEqualStrings("temporary data", user_data);
}

test "StreamingArena chunk management" {
    const backing = std.testing.allocator;

    var arena = StreamingArena.init(backing);
    defer arena.deinit();

    // First chunk
    const chunk1 = try arena.dupe(u8, "chunk 1");
    try std.testing.expectEqualStrings("chunk 1", chunk1);

    arena.nextChunk();

    // Second chunk
    const chunk2 = try arena.dupe(u8, "chunk 2");
    try std.testing.expectEqualStrings("chunk 2", chunk2);

    try std.testing.expectEqual(@as(usize, 2), arena.chunkCount());

    // Release first chunk
    arena.releaseProcessedChunks(1);
}

test "StreamingArena allows skipping chunks" {
    var arena = StreamingArena.init(std.testing.allocator);
    defer arena.deinit();
    arena.nextChunk();
    arena.nextChunk();
    try std.testing.expectEqualStrings("x", try arena.dupe(u8, "x"));
}

test "StreamingArena retains early allocator handles across list growth" {
    var arena = StreamingArena.init(std.testing.allocator);
    defer arena.deinit();
    const first = try arena.chunkAllocator();
    const early = try first.dupe(u8, "early");
    const capacity = arena.chunk_arenas.capacity;
    for (0..capacity) |_| {
        arena.nextChunk();
        _ = try arena.chunkAllocator();
    }
    try std.testing.expect(arena.chunk_arenas.capacity > capacity);
    try std.testing.expect(first.ptr == arena.chunk_arenas.items[0].allocator().ptr);
    try std.testing.expectEqualStrings("late", try first.dupe(u8, "late"));
    try std.testing.expectEqualStrings("early", early);
}

test "StreamingArena releases partially created chunks on allocation failure" {
    const Scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var arena = StreamingArena.init(allocator);
            defer arena.deinit();
            arena.nextChunk();
            arena.nextChunk();
            _ = try arena.dupe(u8, "x");
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scenario.run, .{});
}

test "StreamingArena bounds retained chunks and preserves live handles across releases" {
    var arena = StreamingArena.init(std.testing.allocator);
    defer arena.deinit();
    var previous = try arena.chunkAllocator();
    for (1..100) |index| {
        arena.nextChunk();
        const current = try arena.chunkAllocator();
        _ = try current.alloc(u8, 4096);
        arena.releaseProcessedChunks(index - 1);
        try std.testing.expectEqual(2, arena.chunkCount());
        try std.testing.expectEqualStrings("ok", try previous.dupe(u8, "ok"));
        try std.testing.expect(current.ptr == (try arena.chunkAllocator()).ptr);
        previous = current;
    }
    arena.releaseProcessedChunks(1);
    try std.testing.expectEqual(2, arena.chunkCount());
    arena.releaseProcessedChunks(1000);
    try std.testing.expectEqual(0, arena.chunkCount());
    try std.testing.expectEqualStrings("again", try arena.dupe(u8, "again"));
}
