const std = @import("std");
const ai = @import("ai");
const openai = @import("openai");
const utils = @import("provider-utils");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var mock = utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    mock.setResponse(.{
        .status_code = 200,
        .body =
        \\{"id":"demo","object":"chat.completion","model":"gpt-4o","created":1,"choices":[
        \\  {"index":0,"message":{"role":"assistant","content":"Hello!"},"finish_reason":"stop"}
        \\],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}
        ,
    });
    var provider = openai.createOpenAIWithSettings(allocator, .{
        .api_key = "mock",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();

    var chat = provider.languageModel("gpt-4o");
    var model = chat.asLanguageModel();
    var result = try ai.generateText(allocator, .{ .model = &model, .prompt = "Say hello" });
    defer result.deinit(allocator);
    std.debug.print("{s}\n", .{result.text});
}
