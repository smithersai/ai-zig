const std = @import("std");
const embedding = @import("provider").embedding_model;

/// Validate the complete batch before transferring vectors out of the request arena.
pub fn copyEmbeddings(
    allocator: std.mem.Allocator,
    expected: usize,
    rows: []const []const f32,
    tokens: ?u64,
) !embedding.EmbeddingModelV3.EmbedSuccess {
    if (expected == 0 or rows.len != expected or rows[0].len == 0) return error.InvalidResponse;
    for (rows) |row| {
        if (row.len != rows[0].len) return error.InvalidResponse;
        for (row) |value| if (!std.math.isFinite(value)) return error.InvalidResponse;
    }
    const vectors = try allocator.alloc(embedding.EmbeddingModelV3Embedding, rows.len);
    var filled: usize = 0;
    errdefer {
        for (vectors[0..filled]) |row| allocator.free(row);
        allocator.free(vectors);
    }
    for (rows, vectors) |row, *dest| {
        dest.* = try allocator.dupe(f32, row);
        filled += 1;
    }
    return .{ .embeddings = vectors, .usage = if (tokens) |n| .{ .tokens = n } else null };
}

test "incomplete, inconsistent and nonfinite vectors cannot form a batch" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidResponse, copyEmbeddings(a, 2, &.{&.{1}}, null));
    try std.testing.expectError(error.InvalidResponse, copyEmbeddings(a, 1, &.{&.{}}, null));
    try std.testing.expectError(error.InvalidResponse, copyEmbeddings(a, 2, &.{ &.{1}, &.{ 2, 3 } }, null));
    try std.testing.expectError(error.InvalidResponse, copyEmbeddings(a, 1, &.{&.{std.math.inf(f32)}}, null));
}
