const std = @import("std");
const ai = @import("ai");
const openai = @import("openai");
const utils = @import("provider-utils");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // Example 1: Generate text with an offline OpenAI response
    std.debug.print("Zig AI SDK Example\n", .{});
    std.debug.print("==================\n\n", .{});

    try generateGreeting(allocator);

    // Example 2: Using similarity functions
    std.debug.print("\nSimilarity Functions Example\n", .{});
    std.debug.print("----------------------------\n", .{});

    const vec_a = [_]f64{ 1.0, 0.0, 0.0 };
    const vec_b = [_]f64{ 0.707, 0.707, 0.0 };
    const vec_c = [_]f64{ 0.0, 1.0, 0.0 };

    const sim_ab = ai.cosineSimilarity(&vec_a, &vec_b);
    const sim_ac = ai.cosineSimilarity(&vec_a, &vec_c);
    const sim_bc = ai.cosineSimilarity(&vec_b, &vec_c);

    std.debug.print("Cosine similarity A-B: {d:.4}\n", .{sim_ab});
    std.debug.print("Cosine similarity A-C: {d:.4}\n", .{sim_ac});
    std.debug.print("Cosine similarity B-C: {d:.4}\n", .{sim_bc});

    const dist_ab = ai.euclideanDistance(&vec_a, &vec_b);
    std.debug.print("Euclidean distance A-B: {d:.4}\n", .{dist_ab});

    // Example 3: Generate ID
    std.debug.print("\nID Generation Example\n", .{});
    std.debug.print("---------------------\n", .{});

    const id1 = try ai.generateId(allocator);
    defer allocator.free(id1);
    std.debug.print("Generated ID 1: {s}\n", .{id1});

    const id2 = try ai.createId(allocator, "msg");
    defer allocator.free(id2);
    std.debug.print("Generated ID 2: {s}\n", .{id2});

    // Example 4: Provider info
    std.debug.print("\nAvailable Providers\n", .{});
    std.debug.print("-------------------\n", .{});
    std.debug.print("- OpenAI (GPT-4, GPT-4o, o1, DALL-E, Whisper, TTS)\n", .{});
    std.debug.print("- Anthropic (Claude 3.5, Claude 4)\n", .{});
    std.debug.print("- Google (Gemini)\n", .{});
    std.debug.print("- Azure OpenAI\n", .{});
    std.debug.print("- Amazon Bedrock\n", .{});
    std.debug.print("- Mistral\n", .{});
    std.debug.print("- Cohere\n", .{});
    std.debug.print("- Groq\n", .{});
    std.debug.print("- DeepSeek\n", .{});
    std.debug.print("- xAI (Grok)\n", .{});
    std.debug.print("- Perplexity\n", .{});
    std.debug.print("- Together AI\n", .{});
    std.debug.print("- Fireworks\n", .{});
    std.debug.print("- ElevenLabs (Speech)\n", .{});
    std.debug.print("- Deepgram (Transcription)\n", .{});
    std.debug.print("- Black Forest Labs (FLUX)\n", .{});
    std.debug.print("- And more...\n", .{});

    std.debug.print("\nExample complete!\n", .{});
}

test "the simple example generates a greeting offline" {
    try generateGreeting(std.testing.allocator);
}

fn generateGreeting(allocator: std.mem.Allocator) !void {
    var mock = utils.MockHttpClient.init(allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"id":"demo","object":"chat.completion","created":1,"model":"gpt-4o","choices":[
        \\  {"index":0,"message":{"role":"assistant","content":"Hello, Zig!"},"finish_reason":"stop"}]}
    });

    var provider = openai.createOpenAIWithSettings(allocator, .{
        .api_key = "mock",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();
    var chat = provider.languageModel("gpt-4o");
    var model = chat.asLanguageModel();
    var result = try ai.generateText(allocator, .{ .model = &model, .prompt = "Greet Zig" });
    defer result.deinit(allocator);

    if (mock.requestCount() != 1 or !result.isComplete() or
        !std.mem.eql(u8, result.text, "Hello, Zig!")) return error.UnexpectedGeneration;
    if (!@import("builtin").is_test) std.debug.print("Offline response from {s}: {s}\n", .{ chat.getModelId(), result.text });
}
