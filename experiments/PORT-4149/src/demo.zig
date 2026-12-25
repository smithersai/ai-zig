//! End-to-end slice against mock_server.mjs: index a corpus, ask, get a cited answer.
const std = @import("std");
const provider_utils = @import("provider-utils");
const cohere = @import("cohere");
const Engine = @import("engine.zig").Engine;

const colors = [_][]const u8{ "amber", "cobalt", "crimson", "ivory", "jade", "ochre", "teal", "violet" };
const animals = [_][]const u8{ "badger", "crane", "falcon", "heron", "lynx", "otter", "panther", "stoat", "walrus" };
const rooms = [_][]const u8{ "café", "archive", "greenhouse", "library", "workshop" };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.Usage;
    const origin = args[1];
    const n = try std.fmt.parseInt(usize, args[2], 10);

    const texts = try arena.alloc([]const u8, n);
    for (texts, 0..) |*t, i| t.* = try std.fmt.allocPrint(arena, "Locker {d} holds the {s} {s} badge and opens from the {s} side. 🌊", .{
        i, colors[i % colors.len], animals[i % animals.len], rooms[i % rooms.len],
    });
    const target = n * 2 / 3;
    const question = try std.fmt.allocPrint(arena, "Which badge does locker {d} hold?", .{target});

    var client = provider_utils.http.std_client.StdHttpClient.initWithIo(init.gpa, io);
    var engine: Engine = try .init(init.gpa, .{
        .http = client.asInterface(),
        .api_key = "local-fixture",
        .base_url = try std.fmt.allocPrint(arena, "{s}/v2", .{origin}),
    });
    defer engine.deinit();

    const start = std.Io.Clock.awake.now(io);
    try engine.add(texts);
    const ingest_ms = start.untilNow(io, .awake).toMilliseconds();
    std.debug.print("indexed {d} documents in {d} ms, {d} response bytes\nQ: {s}\nA: ", .{ n, ingest_ms, engine.wire_bytes, question });

    const asked = std.Io.Clock.awake.now(io);
    const answer = try engine.ask(arena, io, question, printText, null);
    std.debug.print("\n   {d} ms total, {d:.3} ms local search\n", .{
        asked.untilNow(io, .awake).toMilliseconds(), @as(f64, @floatFromInt(answer.search_ns)) / 1e6,
    });
    for (answer.citations) |c| std.debug.print("   cited \"{s}\" from {s}, verified: {}\n", .{ c.text, c.source_ids[0], c.verified });
    if (answer.sources[0].id != target) return error.WrongDocument;
    if (answer.citations.len == 0 or !answer.citations[0].verified) return error.CitationNotVerified;

    std.debug.print("original packages/cohere rerank of the same corpus:\n", .{});
    var provider = cohere.createCohereWithSettings(init.gpa, .{ .base_url = engine.options.base_url, .http_client = client.asInterface() });
    var reranker = provider.rerankingModel("rerank-v3.5");
    reranker.doRerank(question, texts, 1, arena, printOriginal, null);

    std.debug.print("failure controls:\n", .{});
    for ([_]struct { []const u8, ?anyerror }{
        .{ "limited", error.RateLimited },
        .{ "ghost", error.InvalidResponse },
        .{ "cut", error.InvalidResponse },
        .{ "tampered", null },
    }) |case| {
        const mode, const expected = case;
        engine.options.base_url = try std.fmt.allocPrint(arena, "{s}/{s}/v2", .{ origin, mode });
        if (engine.ask(arena, io, question, null, null)) |a| {
            if (expected != null or a.citations.len == 0 or a.citations[0].verified) return error.ControlFailed;
            std.debug.print("   {s}: citation reported unverified\n", .{mode});
        } else |err| {
            if (expected == null or err != expected.?) return err;
            std.debug.print("   {s}: error.{s}\n", .{ mode, @errorName(err) });
        }
    }
    engine.options.base_url = "http://127.0.0.1:1/v2";
    if (engine.ask(arena, io, question, null, null)) |_| return error.ControlFailed else |err| {
        if (err != error.ConnectionFailed) return err;
        std.debug.print("   no server: error.{s}\n", .{@errorName(err)});
    }
}

fn printText(_: ?*anyopaque, text: []const u8) void {
    std.debug.print("{s}", .{text});
}

fn printOriginal(results: ?[]cohere.CohereRerankingModel.RerankResult, err: ?anyerror, _: ?*anyopaque) void {
    if (err) |e| return std.debug.print("   error.{s}\n", .{@errorName(e)});
    for (results.?) |r| std.debug.print("   locker {d}, relevance {d:.2}\n", .{ r.index, r.relevance_score });
}
