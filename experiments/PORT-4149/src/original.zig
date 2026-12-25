//! What packages/cohere does today when an application uses it for each job.
const std = @import("std");
const cohere = @import("cohere");
const job = @import("options").job;

pub fn main(init: std.process.Init) !void {
    var provider = cohere.createCohere(init.gpa);
    if (comptime std.mem.eql(u8, job, "chat")) {
        var model = provider.languageModel("command-r");
        std.debug.print("{s}\n", .{model.asLanguageModel().getModelId()});
    } else if (comptime std.mem.eql(u8, job, "embed")) {
        var model = provider.embeddingModel("embed-english-v3.0");
        std.debug.print("{s}\n", .{model.asEmbeddingModel().getModelId()});
    } else {
        var model = provider.rerankingModel("rerank-v3.5");
        // Two documents, no API key, no server, and more results asked for than exist.
        model.doRerank("capital of France?", &.{ "Bananas are yellow.", "Paris is the capital of France." }, 4, init.arena.allocator(), show, null);
    }
}

fn show(results: ?[]cohere.CohereRerankingModel.RerankResult, err: ?anyerror, _: ?*anyopaque) void {
    std.debug.print("error: {any}\n", .{err});
    for (results orelse return) |r| std.debug.print("document {d}: relevance {d:.2}\n", .{ r.index, r.relevance_score });
}
