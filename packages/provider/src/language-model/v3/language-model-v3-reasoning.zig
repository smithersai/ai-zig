const std = @import("std");
const shared = @import("../../shared/v3/index.zig");

/// Reasoning that the model has generated.
pub const LanguageModelV3Reasoning = struct {
    /// The type identifier (always "reasoning")
    type: Type = .reasoning,

    /// The reasoning text.
    text: []const u8,

    /// Optional provider-specific metadata for the reasoning part.
    provider_metadata: ?shared.SharedV3ProviderMetadata = null,

    pub const Type = enum {
        reasoning,

        pub fn toString(self: Type) []const u8 {
            return switch (self) {
                .reasoning => "reasoning",
            };
        }
    };

    const Self = @This();

    /// Create new reasoning content
    pub fn init(text: []const u8) Self {
        return .{
            .text = text,
        };
    }

    /// Create reasoning content with provider metadata
    pub fn initWithMetadata(text: []const u8, metadata: shared.SharedV3ProviderMetadata) Self {
        return .{
            .text = text,
            .provider_metadata = metadata,
        };
    }

    /// Clone the reasoning content
    pub fn clone(self: Self, allocator: std.mem.Allocator) !Self {
        const text = try allocator.dupe(u8, self.text);
        errdefer allocator.free(text);
        const provider_metadata: ?shared.SharedV3ProviderMetadata = if (self.provider_metadata) |pm| try shared.cloneProviderMetadata(allocator, pm) else null;
        return .{
            .type = self.type,
            .text = text,
            .provider_metadata = provider_metadata,
        };
    }

    /// Free memory allocated for this reasoning content
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        if (self.provider_metadata) |*pm| {
            shared.deinitProviderMetadata(allocator, pm);
        }
    }
};

test "LanguageModelV3Reasoning clone frees text when metadata allocation fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var metadata = shared.SharedV3ProviderMetadata.init(arena.allocator());
    var data = @import("../../json-value/index.zig").JsonObject.init(arena.allocator());
    try data.put("key", .{ .string = "value" });
    try shared.setProviderData(&metadata, "test", data);

    const reasoning = LanguageModelV3Reasoning.initWithMetadata("thinking", metadata);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, reasoning.clone(failing.allocator()));
}

test "LanguageModelV3Reasoning basic" {
    const reasoning = LanguageModelV3Reasoning.init("Let me think about this...");
    try std.testing.expectEqualStrings("Let me think about this...", reasoning.text);
    try std.testing.expectEqual(LanguageModelV3Reasoning.Type.reasoning, reasoning.type);
}
