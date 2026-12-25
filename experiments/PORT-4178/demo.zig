//! The first provider dies mid-sentence and the caller never notices.
const std = @import("std");
const ai = @import("ai");
const hedged = @import("hedged.zig");
const mock = @import("mock.zig");

fn plan(r: mock.Request, _: usize) mock.Behavior {
    if (std.mem.eql(u8, r.route, "demo-model:first")) return .{ .gap_ms = 80, .fault = .cut, .fault_at = 5 };
    return .{ .gap_ms = 80 };
}

pub fn main(init: std.process.Init) !void {
    var server: mock.Server = undefined;
    try server.start(init.gpa, init.io, plan);
    defer server.stop();

    var hf = try hedged.HedgedChatModel.init(init.gpa, init.io, .{
        .base_url = server.url(),
        .routes = &.{ "demo-model:first", "demo-model:second" },
    });
    defer hf.deinit();
    var report: hedged.Report = .{};
    hf.report = &report;

    var model = hf.asLanguageModel();
    const result = try ai.streamText(init.gpa, .{
        .model = &model,
        .prompt = "Describe the tide.",
        .callbacks = .{ .on_part = onPart, .on_error = onError, .on_complete = onComplete },
    });
    defer {
        result.deinit();
        init.gpa.destroy(result);
    }
    std.debug.print("attempts={d} takeovers={d} finished by {s}\n", .{ report.attempts, report.takeovers, report.route orelse "nobody" });
}

fn onPart(part: ai.StreamPart, _: ?*anyopaque) void {
    if (part == .text_delta) std.debug.print("{s}", .{part.text_delta.text});
}

fn onError(err: anyerror, _: ?*anyopaque) void {
    std.debug.print("\nfailed: {t}\n", .{err});
}

fn onComplete(_: ?*anyopaque) void {
    std.debug.print("\n", .{});
}
