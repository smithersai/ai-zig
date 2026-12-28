const std = @import("std");
const shared = @import("../../shared/v3/index.zig");

/// An image file that can be used for image editing or variation generation.
pub const ImageModelV3File = union(enum) {
    /// File with binary or base64 data
    file: FileData,
    /// File referenced by URL
    url: UrlData,

    pub const FileData = struct {
        /// The IANA media type of the file, e.g. `image/png`.
        media_type: []const u8,

        /// File data as base64 encoded string or binary data.
        data: Data,

        /// Optional provider-specific metadata.
        provider_options: ?shared.SharedV3ProviderMetadata = null,

        pub const Data = union(enum) {
            base64: []const u8,
            binary: []const u8,
        };
    };

    pub const UrlData = struct {
        /// The URL of the image file.
        url: []const u8,

        /// Optional provider-specific metadata.
        provider_options: ?shared.SharedV3ProviderMetadata = null,
    };

    const Self = @This();

    /// Create a file from base64 data
    pub fn fromBase64(media_type: []const u8, data: []const u8) Self {
        return .{
            .file = .{
                .media_type = media_type,
                .data = .{ .base64 = data },
            },
        };
    }

    /// Create a file from binary data
    pub fn fromBinary(media_type: []const u8, data: []const u8) Self {
        return .{
            .file = .{
                .media_type = media_type,
                .data = .{ .binary = data },
            },
        };
    }

    /// Create a file from URL
    pub fn fromUrl(url: []const u8) Self {
        return .{
            .url = .{
                .url = url,
            },
        };
    }

    /// Check if this is a URL reference
    pub fn isUrl(self: Self) bool {
        return self == .url;
    }

    /// Check if this is file data
    pub fn isFile(self: Self) bool {
        return self == .file;
    }

    /// Get the URL if this is a URL reference
    pub fn getUrl(self: Self) ?[]const u8 {
        return switch (self) {
            .url => |u| u.url,
            .file => null,
        };
    }

    /// Get the media type if this is file data
    pub fn getMediaType(self: Self) ?[]const u8 {
        return switch (self) {
            .file => |f| f.media_type,
            .url => null,
        };
    }

    /// Clone the file
    pub fn clone(self: Self, allocator: std.mem.Allocator) !Self {
        return switch (self) {
            .file => |f| blk: {
                const media_type = try allocator.dupe(u8, f.media_type);
                errdefer allocator.free(media_type);
                const data: FileData.Data = switch (f.data) {
                    .base64 => |d| .{ .base64 = try allocator.dupe(u8, d) },
                    .binary => |d| .{ .binary = try allocator.dupe(u8, d) },
                };
                errdefer switch (data) {
                    .base64, .binary => |d| allocator.free(d),
                };
                const provider_options: ?shared.SharedV3ProviderMetadata = if (f.provider_options) |po| try shared.cloneProviderMetadata(allocator, po) else null;
                break :blk .{ .file = .{ .media_type = media_type, .data = data, .provider_options = provider_options } };
            },
            .url => |u| blk: {
                const url = try allocator.dupe(u8, u.url);
                errdefer allocator.free(url);
                const provider_options: ?shared.SharedV3ProviderMetadata = if (u.provider_options) |po| try shared.cloneProviderMetadata(allocator, po) else null;
                break :blk .{ .url = .{ .url = url, .provider_options = provider_options } };
            },
        };
    }

    /// Free memory
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .file => |*f| {
                allocator.free(f.media_type);
                switch (f.data) {
                    .base64 => |d| allocator.free(d),
                    .binary => |d| allocator.free(d),
                }
                if (f.provider_options) |*po| {
                    shared.deinitProviderMetadata(allocator, po);
                }
            },
            .url => |*u| {
                allocator.free(u.url);
                if (u.provider_options) |*po| {
                    shared.deinitProviderMetadata(allocator, po);
                }
            },
        }
    }
};

test "ImageModelV3File url" {
    const file = ImageModelV3File.fromUrl("https://example.com/image.png");
    try std.testing.expect(file.isUrl());
    try std.testing.expectEqualStrings("https://example.com/image.png", file.getUrl().?);
}

test "ImageModelV3File clone frees earlier copies on allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var metadata = shared.SharedV3ProviderMetadata.init(arena.allocator());
    var data = @import("../../json-value/index.zig").JsonObject.init(arena.allocator());
    try data.put("key", .{ .string = "value" });
    try shared.setProviderData(&metadata, "test", data);

    const file = ImageModelV3File{ .file = .{
        .media_type = "image/png",
        .data = .{ .base64 = "YQ==" },
        .provider_options = metadata,
    } };
    const url = ImageModelV3File{ .url = .{ .url = "https://example.com", .provider_options = metadata } };

    const cases = [_]struct { source: ImageModelV3File, fail_index: usize }{
        .{ .source = file, .fail_index = 1 },
        .{ .source = file, .fail_index = 2 },
        .{ .source = url, .fail_index = 1 },
    };
    for (cases) |case| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = case.fail_index });
        try std.testing.expectError(error.OutOfMemory, case.source.clone(failing.allocator()));
    }
}

test "ImageModelV3File binary" {
    const file = ImageModelV3File.fromBinary("image/png", &[_]u8{ 0x89, 0x50, 0x4E, 0x47 });
    try std.testing.expect(file.isFile());
    try std.testing.expectEqualStrings("image/png", file.getMediaType().?);
}
