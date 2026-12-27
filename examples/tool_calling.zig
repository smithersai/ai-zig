//! Exercise a two-step tool loop with a scripted OpenAI response and no network.
const std = @import("std");
const ai = @import("ai");
const openai = @import("openai");
const utils = @import("provider-utils");

const Weather = struct {
    mock: *utils.MockHttpClient,
    calls: usize = 0,

    fn lookup(input: std.json.Value, ctx: ?*anyopaque) anyerror!std.json.Value {
        const self: *Weather = @ptrCast(@alignCast(ctx.?));
        if (input != .object) return error.InvalidLocation;
        const city = input.object.get("city") orelse return error.InvalidLocation;
        if (city != .string or !std.mem.eql(u8, city.string, "Oslo")) return error.InvalidLocation;

        self.calls += 1;
        // Script the reply to the follow-up request containing this tool result.
        self.mock.setResponse(.{ .body =
            \\{"id":"second","object":"chat.completion","created":2,"model":"gpt-4o","choices":[
            \\  {"index":0,"message":{"role":"assistant","content":"Oslo is sunny."},"finish_reason":"stop"}]}
        });
        return .{ .string = "sunny, 22 C" };
    }
};

pub fn main(init: std.process.Init) !void {
    try run(init.gpa);
}

test "one local tool result reaches the next model request" {
    try run(std.testing.allocator);
}

fn run(allocator: std.mem.Allocator) !void {
    var mock = utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"id":"first","object":"chat.completion","created":1,"model":"gpt-4o","choices":[
        \\  {"index":0,"message":{"role":"assistant","tool_calls":[
        \\    {"id":"call-1","type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Oslo\"}"}}
        \\  ]},"finish_reason":"tool_calls"}]}
    });
    var provider = openai.createOpenAIWithSettings(allocator, .{
        .api_key = "mock",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var chat = provider.languageModel("gpt-4o");
    var model = chat.asLanguageModel();

    const schema = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}
    , .{});
    defer schema.deinit();
    var weather = Weather{ .mock = &mock };
    var result = try ai.generateText(allocator, .{
        .model = &model,
        .prompt = "How is the weather in Oslo?",
        .tools = &.{.{
            .name = "get_weather",
            .description = "Get the weather for a city",
            .parameters = schema.value,
            .execute = Weather.lookup,
        }},
        .context = &weather,
        .max_steps = 2,
    });
    defer result.deinit(allocator);

    if (weather.calls != 1 or mock.requestCount() != 2 or result.steps.len != 2 or
        !std.mem.eql(u8, result.text, "Oslo is sunny.")) return error.UnexpectedToolLoop;
    const follow_up = mock.lastRequest().?.body orelse return error.MissingToolResult;
    const Request = struct {
        messages: []const struct { role: []const u8, tool_call_id: ?[]const u8 = null, content: std.json.Value = .null },
    };
    const sent = try std.json.parseFromSlice(Request, allocator, follow_up, .{ .ignore_unknown_fields = true });
    defer sent.deinit();
    const messages = sent.value.messages;
    if (messages.len != 3) return error.MissingToolResult;
    const tool = messages[2];
    if (!std.mem.eql(u8, tool.role, "tool") or !std.mem.eql(u8, tool.tool_call_id orelse "", "call-1") or
        tool.content != .string or std.mem.indexOf(u8, tool.content.string, "sunny, 22 C") == null)
        return error.MissingToolResult;
    if (!@import("builtin").is_test) std.debug.print("{s}\n", .{result.text});
}
