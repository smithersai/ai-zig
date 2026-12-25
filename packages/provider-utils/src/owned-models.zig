const std = @import("std");

/// Models a provider hands out through `asProvider()`. The returned interfaces point
/// at the model, so it has to live as long as the provider instead of on the stack.
pub const OwnedModels = struct {
    arena: ?std.heap.ArenaAllocator = null,

    pub fn add(self: *OwnedModels, allocator: std.mem.Allocator, model: anytype) error{OutOfMemory}!*@TypeOf(model) {
        if (self.arena == null) self.arena = .init(allocator);
        const owned = try self.arena.?.allocator().create(@TypeOf(model));
        owned.* = model;
        return owned;
    }

    pub fn deinit(self: *OwnedModels) void {
        if (self.arena) |arena| arena.deinit();
        self.arena = null;
    }
};

test "OwnedModels keeps every model until deinit" {
    var models: OwnedModels = .{};
    defer models.deinit();
    const first = try models.add(std.testing.allocator, @as(u32, 1));
    const second = try models.add(std.testing.allocator, @as(u64, 2));
    try std.testing.expectEqual(1, first.*);
    try std.testing.expectEqual(2, second.*);
}
