const std = @import("std");
const testing = std.testing;
const sdk = @import("provider");
const Client = @import("provider-utils").HttpClient;
const compatible = @import("index.zig");

const Chat = sdk.LanguageModelV3;
const Options = sdk.LanguageModelV3CallOptions;
const Json = std.json.Value;

/// Answers with a fixed reply and keeps a parsed copy of the request, because
/// the model frees its request arena before doGenerate returns.
const Recorder = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    reply: []const u8 = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}",
    body: anyerror!Json = error.MissingRequest,

    const vtable: Client.VTable = .{ .request = send, .requestStreaming = noStream, .cancel = null };

    fn send(impl: *anyopaque, req: Client.Request, _: std.mem.Allocator, receive: *const fn (?*anyopaque, Client.Response) void, _: *const fn (?*anyopaque, Client.HttpError) void, ctx: ?*anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(impl));
        self.body = std.json.parseFromSliceLeaky(Json, self.arena.allocator(), req.body.?, .{ .allocate = .alloc_always });
        receive(ctx, .{ .status_code = 200, .headers = &.{}, .body = self.reply });
    }

    fn noStream(_: *anyopaque, _: Client.Request, _: std.mem.Allocator, _: Client.StreamCallbacks) void {
        unreachable;
    }

    fn save(ctx: ?*anyopaque, result: Chat.GenerateResult) void {
        const dest: *?Chat.GenerateResult = @ptrCast(@alignCast(ctx.?));
        dest.* = result;
    }

    fn generate(self: *Recorder, options: Options, allocator: std.mem.Allocator) !Chat.GenerateSuccess {
        var model = compatible.OpenAICompatibleChatLanguageModel.init(testing.allocator, "m1", .{
            .base_url = "https://fixture.invalid/v1",
            .http_client = .{ .impl = self, .vtable = &vtable },
        });
        var result: ?Chat.GenerateResult = null;
        model.asLanguageModel().doGenerate(options, allocator, save, &result);
        return switch (result.?) {
            .success => |reply| reply,
            .failure => |err| err,
        };
    }

    fn request(self: *Recorder, options: Options) !Json {
        _ = try self.generate(options, self.arena.allocator());
        return self.body;
    }

    fn json(self: *Recorder, text: []const u8) !sdk.json_value.JsonValue {
        return .parse(self.arena.allocator(), text);
    }
};

/// Compares JSON by value: key order is ignored, additional keys are not.
fn expectSame(want: Json, got: Json) !void {
    // A float setting of zero may be written as 0 or 0.0.
    if (want == .integer and got == .float)
        return testing.expectEqual(@as(f64, @floatFromInt(want.integer)), got.float);
    try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    switch (want) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry|
                try expectSame(entry.value_ptr.*, got.object.get(entry.key_ptr.*) orelse return error.MissingKey);
            try testing.expectEqual(object.count(), got.object.count());
        },
        .array => |array| {
            try testing.expectEqual(array.items.len, got.array.items.len);
            for (array.items, got.array.items) |a, b| try expectSame(a, b);
        },
        else => try testing.expectEqualDeep(want, got),
    }
}

fn expectJson(want: []const u8, got: Json) !void {
    const parsed = try std.json.parseFromSlice(Json, testing.allocator, want, .{});
    defer parsed.deinit();
    try expectSame(parsed.value, got);
}

test "chat request keeps a tool conversation in order and correlates call ids" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    const body = try http.request(.{ .prompt = &.{
        .{ .role = .system, .content = .{ .system = "Be brief." } },
        .{ .role = .user, .content = .{ .user = &.{ .{ .text = .{ .text = "Oslo" } }, .{ .text = .{ .text = " and Rome?" } } } } },
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .reasoning = .{ .text = "private" } },
            .{ .text = .{ .text = "Checking" } },
            .{ .tool_call = .{ .tool_call_id = "a", .tool_name = "weather", .input = try http.json("{\"city\":\"Oslo\"}") } },
            .{ .text = .{ .text = " both." } },
            .{ .tool_call = .{ .tool_call_id = "b", .tool_name = "weather", .input = try http.json("{\"city\":\"Rome\"}") } },
        } } },
        .{ .role = .tool, .content = .{ .tool = &.{
            .{ .tool_call_id = "b", .tool_name = "weather", .output = .{ .text = .{ .value = "sun" } } },
            .{ .tool_call_id = "a", .tool_name = "weather", .output = .{ .error_text = .{ .value = "timed out" } } },
        } } },
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .tool_call = .{ .tool_call_id = "c", .tool_name = "now", .input = try http.json("{}") } },
        } } },
    } });
    try expectJson(
        \\[{"role":"system","content":"Be brief."},
        \\ {"role":"user","content":"Oslo and Rome?"},
        \\ {"role":"assistant","content":"Checking both.","tool_calls":[
        \\  {"id":"a","type":"function","function":{"name":"weather","arguments":"{\"city\":\"Oslo\"}"}},
        \\  {"id":"b","type":"function","function":{"name":"weather","arguments":"{\"city\":\"Rome\"}"}}]},
        \\ {"role":"tool","tool_call_id":"b","content":"sun"},
        \\ {"role":"tool","tool_call_id":"a","content":"timed out"},
        \\ {"role":"assistant","tool_calls":[{"id":"c","type":"function","function":{"name":"now","arguments":"{}"}}]}]
    , body.object.get("messages").?);
}

test "chat request encodes tool data as JSON strings and reports denied runs" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    const input =
        \\{"say \"hi\"":"line\nbreak","path":"C:\\tmp","control":"\b","city":"Zürich","list":[1,-2.5,null,true,[]],"nested":{"empty":{}}}
    ;
    const value = try http.json(input);
    const body = try http.request(.{ .prompt = &.{
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .tool_call = .{ .tool_call_id = "a", .tool_name = "run", .input = value } },
        } } },
        .{ .role = .tool, .content = .{ .tool = &.{
            .{ .tool_call_id = "a", .tool_name = "run", .output = .{ .json = .{ .value = value } } },
            .{ .tool_call_id = "b", .tool_name = "run", .output = .{ .error_json = .{ .value = value } } },
            .{ .tool_call_id = "c", .tool_name = "run", .output = .{ .execution_denied = .{ .reason = "read only" } } },
            .{ .tool_call_id = "d", .tool_name = "run", .output = .{ .execution_denied = .{} } },
            .{ .tool_call_id = "e", .tool_name = "run", .output = .{ .content = &.{
                .{ .text = .{ .text = "line 1" } },
                .{ .text = .{ .text = "\nline 2" } },
            } } },
        } } },
    } });
    const messages = body.object.get("messages").?.array.items;
    const call = messages[0].object.get("tool_calls").?.array.items[0].object;
    for ([_]Json{ call.get("function").?.object.get("arguments").?, messages[1].object.get("content").?, messages[2].object.get("content").? }) |encoded| {
        try testing.expect(encoded == .string);
        const decoded = try std.json.parseFromSlice(Json, testing.allocator, encoded.string, .{});
        defer decoded.deinit();
        try expectJson(input, decoded.value);
    }
    try testing.expectEqualStrings("read only", messages[3].object.get("content").?.string);
    // An empty result would read as success.
    try testing.expect(messages[4].object.get("content").?.string.len > 0);
    try testing.expectEqualStrings("line 1\nline 2", messages[5].object.get("content").?.string);
}

test "chat rejects unsupported files and rich tool results before transport" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    try testing.expectError(error.UnsupportedFileType, http.request(.{ .prompt = &.{
        .{ .role = .user, .content = .{ .user = &.{
            .{ .text = .{ .text = "Describe this file" } },
            .{ .file = .{ .media_type = "image/png", .data = .{ .binary = "file" } } },
        } } },
    } }));
    try testing.expectError(error.UnsupportedFileType, http.request(.{ .prompt = &.{
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .file = .{ .media_type = "audio/wav", .data = .{ .binary = "file" } } },
        } } },
    } }));
    try testing.expectError(error.UnsupportedToolResultContent, http.request(.{ .prompt = &.{
        .{ .role = .tool, .content = .{ .tool = &.{
            .{ .tool_call_id = "a", .tool_name = "run", .output = .{ .content = &.{
                .{ .text = .{ .text = "See attachment" } },
                .{ .file_url = .{ .url = "https://fixture.invalid/report" } },
            } } },
        } } },
    } }));
    try testing.expectError(error.UnsupportedToolResultContent, http.request(.{ .prompt = &.{
        .{ .role = .assistant, .content = .{ .assistant = &.{
            .{ .tool_result = .{ .tool_call_id = "a", .tool_name = "run", .output = .{ .text = .{ .value = "ok" } } } },
        } } },
    } }));
    try testing.expectError(error.MissingRequest, http.body);
}

test "chat request sends only the settings that were set, including zero" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    try expectJson("{\"model\":\"m1\",\"messages\":[]}", try http.request(.{ .prompt = &.{} }));
    try expectJson(
        \\{"model":"m1","messages":[],"temperature":0,"top_p":0,"seed":0,"frequency_penalty":0,"presence_penalty":0}
    , try http.request(.{ .prompt = &.{}, .temperature = 0, .top_p = 0, .seed = 0, .frequency_penalty = 0, .presence_penalty = 0 }));
    // The seed is beyond 2^53, where a detour through f64 would change it.
    try expectJson(
        \\{"model":"m1","messages":[],"max_tokens":4294967295,"temperature":1.5,"top_p":0.25,
        \\ "seed":-9007199254740993,"frequency_penalty":-0.5,"presence_penalty":0.75,"stop":["END","\n\n"]}
    , try http.request(.{ .prompt = &.{}, .max_output_tokens = std.math.maxInt(u32), .temperature = 1.5, .top_p = 0.25, .seed = -9007199254740993, .frequency_penalty = -0.5, .presence_penalty = 0.75, .stop_sequences = &.{ "END", "\n\n" } }));
}

test "chat request describes function tools and leaves out provider tools" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    const body = try http.request(.{ .prompt = &.{}, .tools = &.{
        .{ .function = .{ .name = "weather", .description = "Forecast", .input_schema = try http.json("{\"required\":[\"days\"]}") } },
        .{ .provider = .{ .id = "other.search", .name = "search", .args = .init(http.arena.allocator()) } },
        .{ .function = .{ .name = "now", .input_schema = try http.json("{}") } },
    } });
    try expectJson(
        \\[{"type":"function","function":{"name":"weather","description":"Forecast","parameters":{"required":["days"]}}},{"type":"function","function":{"name":"now","parameters":{}}}]
    , body.object.get("tools").?);
}

fn generateAndFree(allocator: std.mem.Allocator, http: *Recorder) !void {
    const reply = try http.generate(.{ .prompt = &.{} }, allocator);
    defer {
        for (reply.content) |part| {
            var owned = part;
            owned.deinit(allocator);
        }
        allocator.free(reply.content);
        allocator.free(reply.response.?.metadata.id.?);
        allocator.free(reply.response.?.metadata.model_id.?);
    }
    try testing.expectEqual(.content_filter, reply.finish_reason);
    try testing.expectEqual(null, reply.usage.input_tokens.total);
    try testing.expectEqual(2, reply.content.len);
    try testing.expectEqualStrings("{}", reply.content[1].tool_call.input);
}

test "chat result leaks nothing when any of its allocations fails" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    http.reply =
        \\{"id":"r1","model":"served","choices":[{"finish_reason":"content_filter","message":{"content":"partial",
        \\"tool_calls":[{"id":"a","function":{"name":"now","arguments":"{}"}}]}}]}
    ;
    try testing.checkAllAllocationFailures(testing.allocator, generateAndFree, .{&http});
}

test "structured chat requests preserve schema metadata and JSON object mode" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    const schema = try http.json("{\"type\":\"object\",\"required\":[\"answer\"]}");
    const body = try http.request(.{ .prompt = &.{}, .response_format = .{ .json = .{
        .schema = schema,
        .name = "reply",
        .description = "An answer",
    } } });
    try expectJson(
        \\{"type":"json_schema","json_schema":{"name":"reply","description":"An answer","strict":false,
        \\"schema":{"type":"object","required":["answer"]}}}
    , body.object.get("response_format") orelse return error.MissingResponseFormat);
    const plain = try http.request(.{ .prompt = &.{}, .response_format = .{ .json = .{} } });
    try expectJson("{\"type\":\"json_object\"}", plain.object.get("response_format").?);
}

test "structured chat requests forward forced function selection and tool policies" {
    var http: Recorder = .{};
    defer http.arena.deinit();
    const tools = [_]Options.Tool{.{ .function = .{
        .name = "answer",
        .input_schema = try http.json("{}"),
    } }};
    const body = try http.request(.{ .prompt = &.{}, .tools = &tools, .tool_choice = .{ .tool = .{ .tool_name = "answer" } } });
    try expectJson(
        \\{"type":"function","function":{"name":"answer"}}
    , body.object.get("tool_choice") orelse return error.MissingToolChoice);
    inline for (.{ .auto, .none, .required }) |choice| {
        const request = try http.request(.{ .prompt = &.{}, .tools = &tools, .tool_choice = choice });
        try testing.expectEqualStrings(@tagName(choice), request.object.get("tool_choice").?.string);
    }
}
