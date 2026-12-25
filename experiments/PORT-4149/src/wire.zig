//! Cohere v2 wire format for embed, rerank and grounded chat streams.
//! Responses decode straight into caller storage and anything malformed is an
//! error: no result is ever invented for data the provider did not send.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Scanner = std.json.Scanner;

pub const Error = error{ InvalidResponse, OutOfMemory };

pub const EmbedPurpose = enum { search_document, search_query };

pub fn writeEmbedRequest(
    w: *std.Io.Writer,
    model: []const u8,
    texts: []const []const u8,
    purpose: EmbedPurpose,
) !void {
    for (texts) |t| if (!std.unicode.utf8ValidateSlice(t)) return error.InvalidUtf8;
    const types: []const []const u8 = switch (purpose) {
        .search_document => &.{ "ubinary", "int8" },
        .search_query => &.{ "ubinary", "float" },
    };
    try std.json.Stringify.value(.{
        .model = model,
        .texts = texts,
        .input_type = @tagName(purpose),
        .embedding_types = types,
    }, .{}, w);
}

pub fn writeRerankRequest(
    w: *std.Io.Writer,
    model: []const u8,
    query: []const u8,
    documents: []const []const u8,
    top_n: usize,
) !void {
    if (!std.unicode.utf8ValidateSlice(query)) return error.InvalidUtf8;
    try std.json.Stringify.value(.{
        .model = model,
        .query = query,
        .documents = documents,
        .top_n = top_n,
    }, .{}, w);
}

pub const Document = struct { id: []const u8, data: struct { text: []const u8 } };

pub fn writeChatRequest(
    w: *std.Io.Writer,
    model: []const u8,
    question: []const u8,
    documents: []const Document,
) !void {
    if (!std.unicode.utf8ValidateSlice(question)) return error.InvalidUtf8;
    try std.json.Stringify.value(.{
        .model = model,
        .stream = true,
        .messages = &.{.{ .role = "user", .content = question }},
        .documents = documents,
    }, .{}, w);
}

/// Decodes `n` document rows into `bits` (n * dims / 64 words) and `int8` (n * dims).
pub fn decodeDocuments(arena: Allocator, body: []const u8, dims: usize, bits: []u64, int8: []i8) Error!void {
    return decodeEmbeddings(arena, body, dims, .{ .bits = bits, .int8 = int8 });
}

/// Decodes one query row into `bits` and `float`.
pub fn decodeQuery(arena: Allocator, body: []const u8, dims: usize, bits: []u64, float: []f32) Error!void {
    return decodeEmbeddings(arena, body, dims, .{ .bits = bits, .float = float });
}

const Targets = struct { bits: []u64, int8: ?[]i8 = null, float: ?[]f32 = null };

fn decodeEmbeddings(arena: Allocator, body: []const u8, dims: usize, t: Targets) Error!void {
    var s: Scanner = .initCompleteInput(arena, body);
    defer s.deinit();
    embeddings(&s, arena, dims, t) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
}

fn embeddings(s: *Scanner, arena: Allocator, dims: usize, t: Targets) !void {
    var got_bits = false;
    var got_dense = false;
    if (try s.next() != .object_begin) return error.Unexpected;
    while (try key(s, arena)) |name| {
        if (!std.mem.eql(u8, name, "embeddings")) {
            try s.skipValue();
            continue;
        }
        if (try s.next() != .object_begin) return error.Unexpected;
        while (try key(s, arena)) |kind| {
            if (std.mem.eql(u8, kind, "ubinary")) {
                if (got_bits) return error.Unexpected;
                try matrix(u8, s, std.mem.sliceAsBytes(t.bits), dims / 8);
                got_bits = true;
            } else if (t.int8 != null and std.mem.eql(u8, kind, "int8")) {
                if (got_dense) return error.Unexpected;
                try matrix(i8, s, t.int8.?, dims);
                got_dense = true;
            } else if (t.float != null and std.mem.eql(u8, kind, "float")) {
                if (got_dense) return error.Unexpected;
                try matrix(f32, s, t.float.?, dims);
                got_dense = true;
            } else try s.skipValue();
        }
    }
    if (try s.next() != .end_of_document or !got_bits or !got_dense) return error.Unexpected;
}

fn key(s: *Scanner, arena: Allocator) !?[]const u8 {
    return switch (try s.nextAlloc(arena, .alloc_if_needed)) {
        .object_end => null,
        inline .string, .allocated_string => |name| name,
        else => error.Unexpected,
    };
}

fn matrix(comptime T: type, s: *Scanner, out: []T, columns: usize) !void {
    if (try s.next() != .array_begin) return error.Unexpected;
    var at: usize = 0;
    while (at < out.len) : (at += columns) {
        if (try s.next() != .array_begin) return error.Unexpected;
        for (out[at..][0..columns]) |*v| {
            const text = switch (try s.next()) {
                .number => |n| n,
                else => return error.Unexpected,
            };
            if (T == f32) {
                v.* = try std.fmt.parseFloat(f32, text);
                if (!std.math.isFinite(v.*)) return error.Unexpected;
            } else v.* = try std.fmt.parseInt(T, text, 10);
        }
        if (try s.next() != .array_end) return error.Unexpected;
    }
    if (try s.next() != .array_end) return error.Unexpected;
}

pub const Ranked = struct { index: u32, relevance_score: f32 };

/// Arena-owned ranking whose indices are in range and unique.
pub fn decodeRerank(arena: Allocator, body: []const u8, documents: usize, top_n: usize) Error![]Ranked {
    const Body = struct { results: []Ranked };
    const parsed = std.json.parseFromSliceLeaky(Body, arena, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (parsed.results.len != @min(top_n, documents)) return error.InvalidResponse;
    const seen = try arena.alloc(bool, documents);
    @memset(seen, false);
    for (parsed.results) |r| {
        if (r.index >= documents or seen[r.index] or !std.math.isFinite(r.relevance_score)) return error.InvalidResponse;
        seen[r.index] = true;
    }
    return parsed.results;
}

pub const Citation = struct {
    /// Byte range in the answer. Meaningful only when `verified`.
    start: usize = 0,
    end: usize = 0,
    text: []const u8,
    source_ids: []const []const u8,
    /// The quoted span is exactly what the answer says at that position and every
    /// source is a document that was sent. It does not judge whether the source
    /// supports the claim.
    verified: bool = false,
};

/// Incremental decoder for a grounded chat stream. Input may be split anywhere.
pub const ChatStream = struct {
    /// Must be an arena; everything decoded lives in it.
    arena: Allocator,
    sent_ids: []const []const u8,
    on_text: ?*const fn (?*anyopaque, []const u8) void = null,
    ctx: ?*anyopaque = null,
    line: std.ArrayList(u8) = .empty,
    answer: std.ArrayList(u8) = .empty,
    citations: std.ArrayList(Citation) = .empty,
    finish_reason: ?[]const u8 = null,

    pub fn feed(self: *ChatStream, chunk: []const u8) Error!void {
        var rest = chunk;
        while (std.mem.findScalar(u8, rest, '\n')) |nl| {
            try self.line.appendSlice(self.arena, rest[0..nl]);
            try self.takeLine();
            self.line.clearRetainingCapacity();
            rest = rest[nl + 1 ..];
        }
        try self.line.appendSlice(self.arena, rest);
    }

    /// Fails with `error.InvalidResponse` when the stream ended without `message-end`.
    pub fn finish(self: *ChatStream) Error!void {
        if (self.line.items.len > 0) try self.takeLine();
        self.line.clearRetainingCapacity();
        if (self.finish_reason == null) return error.InvalidResponse;
        for (self.citations.items) |*c| self.verify(c);
    }

    fn takeLine(self: *ChatStream) Error!void {
        const line = std.mem.trimEnd(u8, self.line.items, "\r");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trimStart(u8, line["data:".len..], " ");
        if (std.mem.eql(u8, data, "[DONE]")) return;
        const event = try self.parse(struct { type: []const u8 }, data);
        // `delta.message.citations` is a list in message-start but an object in
        // citation-start, so each event is decoded against its own shape.
        if (std.mem.eql(u8, event.type, "content-delta")) {
            const e = try self.parse(struct { delta: struct { message: struct { content: struct { text: []const u8 = "" } } } }, data);
            const text = e.delta.message.content.text;
            try self.answer.appendSlice(self.arena, text);
            if (self.on_text) |f| f(self.ctx, text);
        } else if (std.mem.eql(u8, event.type, "citation-start")) {
            const Source = struct { id: []const u8 };
            const Raw = struct { start: usize, end: usize, text: []const u8, sources: []const Source };
            const e = try self.parse(struct { delta: struct { message: struct { citations: Raw } } }, data);
            const raw = e.delta.message.citations;
            const ids = try self.arena.alloc([]const u8, raw.sources.len);
            for (ids, raw.sources) |*id, src| id.* = src.id;
            try self.citations.append(self.arena, .{ .start = raw.start, .end = raw.end, .text = raw.text, .source_ids = ids });
        } else if (std.mem.eql(u8, event.type, "message-end")) {
            const e = try self.parse(struct { delta: struct { finish_reason: []const u8 } }, data);
            self.finish_reason = e.delta.finish_reason;
        }
    }

    fn parse(self: *ChatStream, comptime T: type, data: []const u8) Error!T {
        return std.json.parseFromSliceLeaky(T, self.arena, data, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
    }

    /// Provider offsets count code points; the answer is bytes.
    fn verify(self: *ChatStream, c: *Citation) void {
        const answer = self.answer.items;
        const start = byteOffset(answer, c.start) orelse return;
        const end = byteOffset(answer, c.end) orelse return;
        if (start >= end or !std.mem.eql(u8, answer[start..end], c.text) or c.source_ids.len == 0) return;
        for (c.source_ids) |id| {
            for (self.sent_ids) |sent| {
                if (std.mem.eql(u8, id, sent)) break;
            } else return;
        }
        c.start = start;
        c.end = end;
        c.verified = true;
    }
};

fn byteOffset(text: []const u8, code_points: usize) ?usize {
    var at: usize = 0;
    for (0..code_points) |_| {
        if (at >= text.len) return null;
        at += std.unicode.utf8ByteSequenceLength(text[at]) catch return null;
    }
    return if (at <= text.len) at else null;
}

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn repeat(comptime text: []const u8, comptime n: usize) []const u8 {
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ text;
    return out;
}

test "documents decode regardless of key order and unknown fields" {
    var a = testArena();
    defer a.deinit();
    const row8 = "[" ++ comptime repeat("-128,127,", 31) ++ "0,1]";
    const body = "{\"id\":\"x\",\"embeddings\":{\"int8\":[" ++ row8 ++ "],\"future\":{\"a\":[1]},\"ubinary\":[[255,0,1,2,3,4,5,128]]},\"meta\":{}}";
    var bits: [1]u64 = undefined;
    var int8: [64]i8 = undefined;
    try decodeDocuments(a.allocator(), body, 64, &bits, &int8);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 1, 2, 3, 4, 5, 128 }, std.mem.sliceAsBytes(&bits));
    try testing.expectEqual(-128, int8[0]);
    try testing.expectEqual(1, int8[63]);
}

test "malformed embeddings are errors, never vectors" {
    var a = testArena();
    defer a.deinit();
    const good = "[" ++ comptime repeat("1,", 63) ++ "1]";
    const ub = "\"ubinary\":[[1,2,3,4,5,6,7,8]]";
    const bad = [_][]const u8{
        "",
        "{}",
        "{\"embeddings\":{" ++ ub ++ "}}", // int8 missing
        "{\"embeddings\":{\"int8\":[" ++ good ++ "]}}", // ubinary missing
        "{\"embeddings\":{\"int8\":[" ++ good ++ "],\"ubinary\":[[1,2,3,4,5,6,7]]}}", // short row
        "{\"embeddings\":{\"int8\":[" ++ good ++ "],\"ubinary\":[[1,2,3,4,5,6,7,8,9]]}}", // long row
        "{\"embeddings\":{\"int8\":[" ++ good ++ "],\"ubinary\":[[1,2,3,4,5,6,7,256]]}}", // out of range
        "{\"embeddings\":{\"int8\":[" ++ good ++ "," ++ good ++ "]," ++ ub ++ "}}", // extra row
        "{\"embeddings\":{\"int8\":[]," ++ ub ++ "}}", // missing row
        "{\"embeddings\":{\"int8\":[" ++ good ++ "]," ++ ub, // truncated
        "{\"embeddings\":{\"int8\":[" ++ good ++ "]," ++ ub ++ "}} x", // trailing data
        "{\"embeddings\":{" ++ ub ++ "," ++ ub ++ ",\"int8\":[" ++ good ++ "]}}", // duplicate
    };
    var bits: [1]u64 = undefined;
    var int8: [64]i8 = undefined;
    for (bad) |body| try testing.expectError(error.InvalidResponse, decodeDocuments(a.allocator(), body, 64, &bits, &int8));
}

test "rerank rejects positions the caller never sent" {
    var a = testArena();
    defer a.deinit();
    const ok = try decodeRerank(a.allocator(), "{\"results\":[{\"index\":1,\"relevance_score\":0.9},{\"index\":0,\"relevance_score\":0.1}]}", 2, 5);
    try testing.expectEqual(1, ok[0].index);
    for ([_][]const u8{
        "{\"results\":[{\"index\":2,\"relevance_score\":0.9},{\"index\":0,\"relevance_score\":0.1}]}",
        "{\"results\":[{\"index\":1,\"relevance_score\":0.9},{\"index\":1,\"relevance_score\":0.1}]}",
        "{\"results\":[{\"index\":1,\"relevance_score\":0.9}]}",
        "{\"message\":\"no\"}",
    }) |bad| try testing.expectError(error.InvalidResponse, decodeRerank(a.allocator(), bad, 2, 5));
}

const sample =
    "event: message-start\r\ndata: {\"type\":\"message-start\",\"id\":\"1\",\"delta\":{\"message\":{\"role\":\"assistant\",\"content\":[],\"citations\":[]}}}\r\n\r\n" ++
    "data: {\"type\":\"content-delta\",\"index\":0,\"delta\":{\"message\":{\"content\":{\"text\":\"Café \xf0\x9f\x8c\x8a \"}}}}\n\n" ++
    ": keep-alive\n\n" ++
    "data: {\"type\":\"content-delta\",\"index\":0,\"delta\":{\"message\":{\"content\":{\"text\":\"opens at 9.\"}}}}\n\n" ++
    "data: {\"type\":\"citation-start\",\"index\":0,\"delta\":{\"message\":{\"citations\":{\"start\":7,\"end\":17,\"text\":\"opens at 9\",\"sources\":[{\"type\":\"document\",\"id\":\"d4\"}]}}}}\n\n" ++
    "data: {\"type\":\"citation-start\",\"index\":1,\"delta\":{\"message\":{\"citations\":{\"start\":7,\"end\":17,\"text\":\"opens at 8\",\"sources\":[{\"type\":\"document\",\"id\":\"d4\"}]}}}}\n\n" ++
    "data: {\"type\":\"citation-start\",\"index\":2,\"delta\":{\"message\":{\"citations\":{\"start\":0,\"end\":4,\"text\":\"Café\",\"sources\":[{\"type\":\"document\",\"id\":\"d9\"}]}}}}\n\n" ++
    "data: {\"type\":\"citation-start\",\"index\":3,\"delta\":{\"message\":{\"citations\":{\"start\":0,\"end\":999,\"text\":\"Café\",\"sources\":[{\"type\":\"document\",\"id\":\"d4\"}]}}}}\n\n" ++
    "data: {\"type\":\"message-end\",\"delta\":{\"finish_reason\":\"COMPLETE\"}}\n\n";

test "chat stream survives a split at every byte and checks citations by code point" {
    for (0..sample.len + 1) |cut| {
        var a = testArena();
        defer a.deinit();
        var c: ChatStream = .{ .arena = a.allocator(), .sent_ids = &.{"d4"} };
        try c.feed(sample[0..cut]);
        try c.feed(sample[cut..]);
        try c.finish();
        try testing.expectEqualStrings("Café \xf0\x9f\x8c\x8a opens at 9.", c.answer.items);
        try testing.expectEqual(4, c.citations.items.len);
        const good = c.citations.items[0];
        try testing.expect(good.verified);
        try testing.expectEqualStrings("opens at 9", c.answer.items[good.start..good.end]);
        for (c.citations.items[1..]) |bad| try testing.expect(!bad.verified); // wrong text, unknown source, out of range
    }
}

test "chat stream without message-end is an error" {
    var a = testArena();
    defer a.deinit();
    var c: ChatStream = .{ .arena = a.allocator(), .sent_ids = &.{} };
    try c.feed("data: {\"type\":\"content-delta\",\"delta\":{\"message\":{\"content\":{\"text\":\"half\"}}}}\n\n");
    try testing.expectError(error.InvalidResponse, c.finish());
}
