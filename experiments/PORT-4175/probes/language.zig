//! As `embedding.zig`, for text generation.
const std = @import("std");
const vertex = @import("google-vertex");
const provider = @import("provider");

fn onResult(_: ?*anyopaque, result: provider.LanguageModelV3.GenerateResult) void {
    std.debug.print("{s}\n", .{@tagName(result)});
}

pub fn main() void {
    const gpa = std.heap.page_allocator;
    var p = vertex.createVertexWithSettings(gpa, .{ .base_url = "http://127.0.0.1:9", .api_key = "FAKE" });
    var model = p.languageModel("gemini-2.0-flash");
    model.doGenerate(.{ .prompt = &.{} }, gpa, onResult, null);
}
