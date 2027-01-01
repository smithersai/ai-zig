//! Shows what `@import("deepseek")` gives an application today. See README.md.
const std = @import("std");
const deepseek = @import("deepseek");

pub fn main() void {
    var provider = deepseek.createDeepSeek(std.heap.page_allocator);
    std.debug.print("{s}\n", .{provider.languageModel("deepseek-reasoner").getModelId()});
}
