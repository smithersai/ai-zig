const std = @import("std");
const json_value = @import("../../json-value/index.zig");

/// Additional provider-specific metadata.
/// Metadata are additional outputs from the provider.
/// They are passed through to the provider from the AI SDK
/// and enable provider-specific functionality
/// that can be fully encapsulated in the provider.
///
/// This enables us to quickly ship provider-specific functionality
/// without affecting the core AI SDK.
///
/// The outer map is keyed by the provider name, and the inner
/// map is keyed by the provider-specific metadata key.
///
/// Example structure:
/// ```
/// {
///   "anthropic": {
///     "cacheControl": { "type": "ephemeral" }
///   }
/// }
/// ```
pub const SharedV3ProviderMetadata = std.StringHashMap(json_value.JsonObject);

/// Deep copy of provider metadata or provider options
pub fn cloneProviderMetadata(
    allocator: std.mem.Allocator,
    metadata: SharedV3ProviderMetadata,
) error{OutOfMemory}!SharedV3ProviderMetadata {
    var copy = SharedV3ProviderMetadata.init(allocator);
    errdefer deinitProviderMetadata(allocator, &copy);
    try copy.ensureTotalCapacity(metadata.count());
    var iter = metadata.iterator();
    while (iter.next()) |entry| {
        const name = try allocator.dupe(u8, entry.key_ptr.*);
        errdefer allocator.free(name);
        copy.putAssumeCapacity(name, try cloneJsonObject(allocator, entry.value_ptr.*));
    }
    return copy;
}

/// Free metadata returned by `cloneProviderMetadata`
pub fn deinitProviderMetadata(allocator: std.mem.Allocator, metadata: *SharedV3ProviderMetadata) void {
    var iter = metadata.iterator();
    while (iter.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        deinitJsonObject(allocator, entry.value_ptr.*);
    }
    metadata.deinit();
}

/// Deep copy of a JSON object
pub fn cloneJsonObject(allocator: std.mem.Allocator, object: json_value.JsonObject) error{OutOfMemory}!json_value.JsonObject {
    return (try (json_value.JsonValue{ .object = object }).clone(allocator)).object;
}

/// Free an object returned by `cloneJsonObject`
pub fn deinitJsonObject(allocator: std.mem.Allocator, object: json_value.JsonObject) void {
    var value = json_value.JsonValue{ .object = object };
    value.deinit(allocator);
}

/// Create a new empty provider metadata map
pub fn createProviderMetadata(allocator: std.mem.Allocator) SharedV3ProviderMetadata {
    return SharedV3ProviderMetadata.init(allocator);
}

/// Helper to get metadata for a specific provider
pub fn getProviderData(metadata: SharedV3ProviderMetadata, provider: []const u8) ?json_value.JsonObject {
    return metadata.get(provider);
}

/// Helper to set metadata for a specific provider
pub fn setProviderData(
    metadata: *SharedV3ProviderMetadata,
    provider: []const u8,
    data: json_value.JsonObject,
) !void {
    try metadata.put(provider, data);
}

/// Merge two provider metadata maps
/// Values from `other` will override values in `base` for the same keys
pub fn mergeProviderMetadata(
    allocator: std.mem.Allocator,
    base: SharedV3ProviderMetadata,
    other: SharedV3ProviderMetadata,
) !SharedV3ProviderMetadata {
    var result = SharedV3ProviderMetadata.init(allocator);
    errdefer result.deinit();

    // Copy base
    var base_iter = base.iterator();
    while (base_iter.next()) |entry| {
        try result.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    // Merge/override with other
    var other_iter = other.iterator();
    while (other_iter.next()) |entry| {
        try result.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    return result;
}

test "SharedV3ProviderMetadata creation" {
    const allocator = std.testing.allocator;

    var metadata = createProviderMetadata(allocator);
    defer metadata.deinit();

    var anthropic_data = json_value.JsonObject.init(allocator);
    defer anthropic_data.deinit();

    try anthropic_data.put("cacheControl", json_value.JsonValue{ .string = "ephemeral" });
    try setProviderData(&metadata, "anthropic", anthropic_data);

    const retrieved = getProviderData(metadata, "anthropic");
    try std.testing.expect(retrieved != null);
}
