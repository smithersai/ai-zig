//! The first thing a user of `google-vertex` would write. It must compile
//! before the package can be used at all; on the base commit it does not.
const std = @import("std");
const vertex = @import("google-vertex");
const provider = @import("provider");

fn onResult(_: ?*anyopaque, result: provider.EmbeddingModelV3.EmbedResult) void {
    std.debug.print("{s}\n", .{@tagName(result)});
}

pub fn main() void {
    const gpa = std.heap.page_allocator;
    var p = vertex.createVertexWithSettings(gpa, .{ .base_url = "http://127.0.0.1:9", .api_key = "FAKE" });
    var model = p.embeddingModel("text-embedding-005");
    model.doEmbed(.{ .values = &.{"hello"} }, gpa, onResult, null);
}
