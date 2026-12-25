//! Shows which headers `google-vertex` attaches when it is given an API key.
//! Exits 1 when the key is not among them.
const std = @import("std");
const vertex = @import("google-vertex");

pub fn main() !u8 {
    const gpa = std.heap.page_allocator;
    var p = vertex.createVertexWithSettings(gpa, .{ .base_url = "http://127.0.0.1:9", .api_key = "FAKE" });
    const config = p.embeddingModel("text-embedding-005").config;
    var headers = try config.headers_fn.?(&config, gpa);
    var found = false;
    var it = headers.iterator();
    while (it.next()) |h| {
        std.debug.print("{s}: {s}\n", .{ h.key_ptr.*, h.value_ptr.* });
        found = found or std.mem.find(u8, h.value_ptr.*, "FAKE") != null;
    }
    std.debug.print("API key sent: {}\n", .{found});
    return if (found) 0 else 1;
}
