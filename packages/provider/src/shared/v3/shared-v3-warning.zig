const std = @import("std");

/// Warning from the model.
///
/// For example, that certain features are unsupported or compatibility
/// functionality is used (which might lead to suboptimal results).
pub const SharedV3Warning = union(enum) {
    /// A feature is not supported by the model.
    unsupported: UnsupportedWarning,
    /// A compatibility feature is used that might lead to suboptimal results.
    compatibility: CompatibilityWarning,
    /// Other warning.
    other: OtherWarning,

    pub const UnsupportedWarning = struct {
        /// The feature that is not supported.
        feature: []const u8,
        /// Additional details about the warning.
        details: ?[]const u8 = null,
    };

    pub const CompatibilityWarning = struct {
        /// The feature that is used in a compatibility mode.
        feature: []const u8,
        /// Additional details about the warning.
        details: ?[]const u8 = null,
    };

    pub const OtherWarning = struct {
        /// The message of the warning.
        message: []const u8,
    };

    /// Create an unsupported feature warning
    pub fn unsupportedFeature(feature: []const u8, details: ?[]const u8) SharedV3Warning {
        return .{ .unsupported = .{
            .feature = feature,
            .details = details,
        } };
    }

    /// Create a compatibility warning
    pub fn compatibilityMode(feature: []const u8, details: ?[]const u8) SharedV3Warning {
        return .{ .compatibility = .{
            .feature = feature,
            .details = details,
        } };
    }

    /// Create an other warning
    pub fn otherWarning(message: []const u8) SharedV3Warning {
        return .{ .other = .{
            .message = message,
        } };
    }

    /// Copy warnings together with their text, so that they outlive the
    /// allocator the originals came from.
    pub fn cloneSlice(allocator: std.mem.Allocator, warnings: []const SharedV3Warning) error{OutOfMemory}![]SharedV3Warning {
        const copies = try allocator.alloc(SharedV3Warning, warnings.len);
        var filled: usize = 0;
        errdefer {
            for (copies[0..filled]) |copy| copy.freeClonedText(allocator);
            allocator.free(copies);
        }
        for (copies, warnings) |*copy, warning| {
            copy.* = switch (warning) {
                inline .unsupported, .compatibility => |w, tag| blk: {
                    const feature = try allocator.dupe(u8, w.feature);
                    errdefer allocator.free(feature);
                    break :blk @unionInit(SharedV3Warning, @tagName(tag), .{
                        .feature = feature,
                        .details = if (w.details) |text| try allocator.dupe(u8, text) else null,
                    });
                },
                .other => |w| otherWarning(try allocator.dupe(u8, w.message)),
            };
            filled += 1;
        }
        return copies;
    }

    /// Release a slice returned by cloneSlice, including its owned strings.
    pub fn freeClonedSlice(allocator: std.mem.Allocator, copies: []const SharedV3Warning) void {
        for (copies) |copy| copy.freeClonedText(allocator);
        allocator.free(copies);
    }

    fn freeClonedText(self: SharedV3Warning, allocator: std.mem.Allocator) void {
        switch (self) {
            inline .unsupported, .compatibility => |w| {
                allocator.free(w.feature);
                if (w.details) |text| allocator.free(text);
            },
            .other => |w| allocator.free(w.message),
        }
    }

    /// Get the warning type as a string
    pub fn warningType(self: SharedV3Warning) []const u8 {
        return switch (self) {
            .unsupported => "unsupported",
            .compatibility => "compatibility",
            .other => "other",
        };
    }

    /// Get a human-readable description of the warning
    pub fn describe(self: SharedV3Warning, allocator: std.mem.Allocator) ![]const u8 {
        var list: std.Io.Writer.Allocating = .init(allocator);
        defer list.deinit();
        const writer = &list.writer;

        switch (self) {
            .unsupported => |w| {
                try writer.print("Unsupported feature: {s}", .{w.feature});
                if (w.details) |d| {
                    try writer.print(" ({s})", .{d});
                }
            },
            .compatibility => |w| {
                try writer.print("Compatibility mode: {s}", .{w.feature});
                if (w.details) |d| {
                    try writer.print(" ({s})", .{d});
                }
            },
            .other => |w| {
                try writer.print("Warning: {s}", .{w.message});
            },
        }

        return list.toOwnedSlice();
    }
};

test "SharedV3Warning unsupported" {
    const warning = SharedV3Warning.unsupportedFeature("streaming", "Model does not support streaming");
    try std.testing.expectEqualStrings("unsupported", warning.warningType());

    switch (warning) {
        .unsupported => |w| {
            try std.testing.expectEqualStrings("streaming", w.feature);
            try std.testing.expectEqualStrings("Model does not support streaming", w.details.?);
        },
        else => unreachable,
    }
}

test "SharedV3Warning compatibility" {
    const warning = SharedV3Warning.compatibilityMode("function calling", null);
    try std.testing.expectEqualStrings("compatibility", warning.warningType());
}

test "SharedV3Warning other" {
    const warning = SharedV3Warning.otherWarning("Something went wrong");
    try std.testing.expectEqualStrings("other", warning.warningType());
}

test "SharedV3Warning cloneSlice copies the text" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkCloneSlice, .{});
}

fn checkCloneSlice(allocator: std.mem.Allocator) !void {
    var feature = "topK".*;
    var details = "not supported".*;
    const copies = try SharedV3Warning.cloneSlice(allocator, &.{
        SharedV3Warning.unsupportedFeature(&feature, &details),
        SharedV3Warning.compatibilityMode(&feature, null),
        SharedV3Warning.otherWarning(&details),
    });
    defer SharedV3Warning.freeClonedSlice(allocator, copies);
    @memset(&feature, 0);
    @memset(&details, 0);

    try std.testing.expectEqualStrings("topK", copies[0].unsupported.feature);
    try std.testing.expectEqualStrings("not supported", copies[0].unsupported.details.?);
    try std.testing.expectEqualStrings("topK", copies[1].compatibility.feature);
    try std.testing.expectEqual(null, copies[1].compatibility.details);
    try std.testing.expectEqualStrings("not supported", copies[2].other.message);
}
