# Zig AI SDK

A comprehensive AI SDK for Zig, ported from the Vercel AI SDK. This SDK provides a unified interface for interacting with various AI providers.

## Features

- **Multiple providers** share common model and transport interfaces.
- **Streaming**: Callback-based streaming for real-time responses
- **Tool Calling**: Full support for function/tool calling
- **Structured Output**: Generate structured JSON objects
- **Embeddings**: Text embedding generation with similarity functions
- **Image Generation**: Create images from text prompts
- **Speech Synthesis**: Text-to-speech capabilities
- **Transcription**: Speech-to-text capabilities
- **Middleware**: Extensible request/response transformation
- **Memory Safe**: Uses arena allocators for efficient memory management
- **Testable**: MockHttpClient for unit testing without network calls
- **Type-Erased HTTP**: Pluggable HTTP client interface via vtables

## Provider capabilities

A provider module can expose model IDs or request builders before it can send requests. The following table groups the operations that have a transport implementation. Supply the provider settings and HTTP client required by the adapter. The SDK tests use offline fixtures.

| Operation | Provider modules |
| --- | --- |
| Chat | OpenAI, Azure OpenAI, Anthropic, Google, Google Vertex AI, Mistral |
| OpenAI-compatible chat | OpenAI Compatible, Groq, DeepSeek, xAI, Perplexity, Together AI, Fireworks, Cerebras, DeepInfra, Hugging Face |
| Embeddings | OpenAI, Azure OpenAI, Google, Google Vertex AI, Mistral, Amazon Bedrock, Cohere, OpenAI Compatible, Together AI, Fireworks, DeepInfra |
| Image generation | OpenAI, Azure OpenAI, Google, Google Vertex AI |
| Speech synthesis and transcription | OpenAI, Azure OpenAI |
| Transcription through the concrete model | Groq |
| Reranking through the concrete model | Cohere |

Streaming support varies by adapter. The OpenAI-compatible chat adapter returns `UnsupportedStreaming`, including for xAI. Amazon Bedrock and Cohere chat return `UnsupportedGeneration` for ordinary calls and `UnsupportedStreaming` for streaming calls.

### Modules with configuration or request helpers only

AssemblyAI, Black Forest Labs, Deepgram, ElevenLabs, Fal, Gladia, Hume, LMNT, Luma, Replicate and Rev AI have no generation transport in this SDK. Their generic provider factories do not return callable models. For example, `LumaProvider.imageModel` exposes model metadata, while `asProvider().imageModel` returns `NoSuchModel`. Luma image and video generation are unavailable.

## Installation

Use Zig 0.17.1. To build and test the SDK from source, run

```sh
git clone https://github.com/smithersai/ai-zig.git
cd ai-zig
zig build
zig build test
```

To use this checkout from a sibling Zig project, add a local dependency
inside the project's `build.zig.zon` dependencies table.

```zig
.zig_ai_sdk = .{ .path = "../ai-zig" },
```

In `build.zig`, expose the modules used in the quick start to your executable.
This assumes `exe`, `target` and `optimize` are already defined.

```zig
const sdk = b.dependency("zig_ai_sdk", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ai", sdk.module("ai"));
exe.root_module.addImport("openai", sdk.module("openai"));
exe.root_module.addImport("provider-utils", sdk.module("provider-utils"));
```

## Quick Start

Run `zig build quick-start` in the checkout. This [example](examples/quick-start.zig) sends a request to an in-memory HTTP client and prints `Hello!` without a provider account. The first build downloads the pinned JSON Schema validator. If the dependency is missing, run `zig build --fetch` with network access.

To try these snippets as a consumer, run [`./scripts/check-quick-start.sh`](scripts/check-quick-start.sh) from the repository root. It creates a temporary project, reads the two installation blocks and the example below from this README, builds them together and checks that the program prints `Hello!`.

Update the affected pages in the same change as a [linked test](.smithers/doc-tests.json). [Smithers dependency checks](https://github.com/smithersai/action/blob/9ffe28243c293febcd2731bfdc5abe06d56b2dc0/docs/impact.md)

```zig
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
```

`generateText` makes one request per step by default. Set `.max_retries = 1` to
allow one additional attempt for a timeout, HTTP 408, 429 or 5xx response.
An explicit `.retry_policy` takes precedence over `.max_retries` and controls
backoff and jitter. Providers must supply an error diagnostic to trigger a retry.
An extra attempt can incur a charge. A retry repeats only the failed model call.
`streamText` never replays a stream. Its retry fields remain for compatibility.

A `RequestContext` stops generation at model and tool boundaries, during
retry backoff and between stream callbacks. It cannot interrupt a blocked
provider call. For cancellation during HTTP I/O, use the request controls
described under [HTTP Client Interface](#http-client-interface).

### Token usage

Text and object results expose `usage.total_tokens` for the last model call.
For text generation, `total_usage.total_tokens` sums all steps, including tool
rounds. Both fields count only reported input and output totals. A missing
count contributes nothing, so the sum can be incomplete. If neither count
is available the field is `null`, while `totalTokens()` returns zero. Cached
and reasoning tokens are breakdowns and never count twice. Sums saturate
at the maximum `u64` value.

### Streaming error diagnostics

The OpenAI, Anthropic, Google and Mistral chat adapters use `postEventStream`.
The helper resets the optional diagnostic before preparing each request.
Use a separate diagnostic for each concurrent call. Log only the error kind,
HTTP status and retry flag. Provider messages and response bodies can contain
private data.

For non-2xx streams, the helper discards the error body unless you request a
diagnostic. It retains at most the first 2,048 bytes. After upgrading, an
oversized JSON error may yield a generic HTTP message if the excerpt ends
mid-document. Use the status and kind for error handling.

### Structured output

`generateObject` and `streamObject` validate the final JSON object or array. A malformed or unsupported schema returns `error.InvalidSchema` before a model call. A mismatch returns `error.ValidationError` or triggers the stream’s `on_error` callback. Partial updates are provisional. Only a validated result triggers `.finish`.

When upgrading, check your schemas against the [supported Draft 2020-12 subset](packages/ai/src/generate-object/schema-profile.json). It includes nested properties, required fields, array items, length and numeric bounds, enums and composition. Unknown keywords, including `$ref`, `format` and `pattern`, are rejected. Expand references or validate additional constraints in your application. An empty schema `{}` accepts any parsed object or array.

### Request middleware

Run the chain explicitly before calling a model. Pass the resulting `request.settings` to `generateText` or `streamText`. Both callbacks keep their previous behavior when the corresponding context field is absent.

```zig
var chain = ai.MiddlewareChain.init(allocator);
defer chain.deinit();
try chain.useRequest(ai.middleware.RateLimitMiddleware.process);
try chain.useRequest(ai.middleware.DefaultSettingsMiddleware.process);

var limiter = ai.middleware.RateLimitMiddleware{ .requests_per_minute = 30 };
var context = ai.MiddlewareContext.init(allocator);
defer context.deinit();
context.rate_limiter = &limiter;
context.default_settings = .{ .defaults = .{ .temperature = 0.5, .max_output_tokens = 128 } };

var request = ai.MiddlewareRequest{ .settings = .{ .temperature = 0 } };
try chain.processRequest(&request, &context);
// The request keeps temperature 0 and receives max_output_tokens 128.
```

Defaults fill only null settings. A supplied empty stop list stays empty. Keep any borrowed stop sequences alive until the model call finishes.

Each limiter counts requests in fixed 60-second windows starting with the first accepted request. A quota of zero denies every request. An excess request returns `error.RateLimitExceeded` and stops the chain without extending the window. Keep the limiter alive across requests and reuse its pointer in each context that shares the quota. Serialize access to a shared limiter.

### OpenAI-compatible adapter

Pass an HTTP client in `OpenAICompatibleConfig.http_client` to send chat and embedding requests. The client must finish its callbacks before returning. The caller owns the returned content, response metadata and embedding vectors through the result allocator. Per-call headers override configured headers regardless of case. Missing clients report `NoHttpClient`. This adapter reports `UnsupportedStreaming` through the error callback until it supports server-sent events.

## Streaming Example

Run `zig build streaming` for the [offline streaming example](examples/streaming.zig). It splits one server-sent event across HTTP chunks and checks the completed text after the two callbacks.

```zig
const callbacks = ai.StreamCallbacks{
    .on_part = struct {
        fn f(part: ai.StreamPart, _: ?*anyopaque) void {
            switch (part) {
                .text_delta => |delta| {
                    std.debug.print("{s}", .{delta.text});
                },
                else => {},
            }
        }
    }.f,
    .on_error = struct {
        fn f(err: anyerror, _: ?*anyopaque) void {
            std.debug.print("Error: {}\n", .{err});
        }
    }.f,
    .on_complete = struct {
        fn f(_: ?*anyopaque) void {
            std.debug.print("\nDone!\n", .{});
        }
    }.f,
};

const result = try ai.streamText(allocator, .{
    .model = &model,
    .prompt = "Tell me a story",
    .callbacks = callbacks,
});
defer {
    result.deinit();
    allocator.destroy(result);
}
```

## Tool Calling Example

Run `zig build tool-calling` for the [offline tool example](examples/tool_calling.zig). It checks that a local weather lookup runs once and that the next request carries the tool result and call ID.

```zig
const tool = ai.ToolDefinition{
    .name = "get_weather",
    .description = "Get the weather for a location",
    .parameters = weather_schema, // JSON Schema as a std.json.Value
    .execute = struct {
        fn f(input: std.json.Value, _: ?*anyopaque) anyerror!std.json.Value {
            _ = input; // The arguments the model chose
            return .{ .string = "Sunny, 72°F" };
        }
    }.f,
};

var result = try ai.generateText(allocator, .{
    .model = &model,
    .prompt = "What's the weather in San Francisco?",
    .tools = &.{tool},
    .max_steps = 5,
});
defer result.deinit(allocator);
```

Tools run while steps remain, and their results are sent back to the model. A call to a tool without `execute` ends the loop and is returned in `result.tool_calls`. `streamText` accepts the same tool settings.

## Embeddings Example

```zig
const embed = @import("ai").embed;

// Generate embedding
var result = try embed(allocator, .{
    .model = &embedding_model,
    .value = "Hello, world!",
});
defer result.deinit(allocator);

// Calculate similarity
const similarity = ai.cosineSimilarity(result.embedding.values, other_embedding);
```

## Building

```bash
# Build all packages
zig build

# Run tests
zig build test

# Run the offline text generation, streaming and tool checks with leak detection
zig build test-examples

# Generate text offline and demonstrate the SDK helpers
zig build run-example
```

Run `zig build bench -Doptimize=ReleaseFast` to benchmark the offline SSE
parser. Each batch feeds 32 events with 8 KiB text fields in 64-byte chunks,
4 KiB chunks or whole frames. Callbacks verify the event type, payload and
count, including suppression of the final markers. After warming up once,
the benchmark reports nine samples and the median nanoseconds per batch.
`buffer_bytes` sums the retained capacities of the line and data buffers.
Compare runs on the same machine and Zig version.

## Architecture

The SDK uses several key patterns:

1. **Arena Allocators**: Request-scoped memory management
2. **Vtable Pattern**: Interface abstraction for models and HTTP clients
3. **Callback-based Streaming** with SSE parsing and synchronous completion
4. **Provider Abstraction**: Unified interface across providers
5. **Type-Erased HTTP**: Pluggable `HttpClient` interface for real and mock implementations

### HTTP Client Interface

OpenAI chat requires an HTTP client. `createOpenAI(allocator)` leaves it unset.
To use Zig's standard HTTP client, pass its interface in the provider settings.
Keep the client alive until all provider calls have returned.

```zig
const provider_utils = @import("provider-utils");
var http = provider_utils.createStdHttpClient(allocator);
defer http.deinit();
var provider = openai.createOpenAIWithSettings(allocator, .{
    .http_client = http.asInterface(),
});
defer provider.deinit();
```

For direct `HttpClient.Request` calls and the `postToApi`, `postJsonToApi` and
`postJsonToApiStreaming` helpers, set `timeout_ms` or pass an `abort_signal`
pointing to a `std.Io.Event`. A zero timeout or an already set event prevents
dispatch. Keep the event alive until the call returns.

The standard client uses a concurrent I/O task for these options. Its response
and stream callbacks can run on that task. The call waits for it to finish.
A custom I/O backend must support concurrency and cancellation. Without either
option the standard client runs inline and observes `cancel()` at I/O and
callback boundaries. Calling `cancel()` affects all active requests on the
client. Use a separate event to cancel just one request.

## Memory Management

```zig
// Arena allocator for request scope
var arena = std.heap.ArenaAllocator.init(allocator);
defer arena.deinit();

// Use arena for request processing
const result = try processRequest(arena.allocator());

// Data is automatically freed when arena is deinitialized
```

## Project Structure

```
zig-ai-sdk/
├── build.zig           # Root build configuration
├── build.zig.zon       # Package manifest
├── packages/
│   ├── ai/             # High-level API (generateText, streamText, etc.)
│   ├── provider/       # Core provider interfaces and types
│   ├── provider-utils/ # HTTP client, streaming utilities
│   ├── openai/         # OpenAI provider
│   ├── anthropic/      # Anthropic provider
│   ├── google/         # Google AI provider
│   ├── google-vertex/  # Google Vertex AI provider
│   ├── azure/          # Azure OpenAI provider
│   ├── amazon-bedrock/ # Amazon Bedrock provider
│   ├── mistral/        # Mistral provider
│   ├── cohere/         # Cohere provider
│   ├── groq/           # Groq provider
│   ├── deepseek/       # DeepSeek provider
│   ├── xai/            # xAI (Grok) provider
│   ├── perplexity/     # Perplexity provider
│   ├── togetherai/     # Together AI provider
│   ├── fireworks/      # Fireworks provider
│   ├── cerebras/       # Cerebras provider
│   ├── deepinfra/      # DeepInfra provider
│   ├── replicate/      # Replicate provider
│   ├── huggingface/    # HuggingFace provider
│   ├── openai-compatible/ # OpenAI-compatible base
│   ├── elevenlabs/     # ElevenLabs speech provider
│   ├── lmnt/           # LMNT speech provider
│   ├── hume/           # Hume AI provider
│   ├── deepgram/       # Deepgram transcription provider
│   ├── assemblyai/     # AssemblyAI transcription provider
│   ├── gladia/         # Gladia transcription provider
│   ├── revai/          # Rev AI transcription provider
│   ├── fal/            # Fal image provider
│   ├── luma/           # Luma image provider
│   └── black-forest-labs/ # Black Forest Labs (FLUX) provider
├── examples/
│   └── simple.zig      # Example usage
└── tests/
    └── integration/    # Integration tests
```

## Requirements

- Zig 0.17.1

## Testing

The SDK includes comprehensive unit tests for all providers:

```bash
# Run all offline tests
zig build test
```

### MockHttpClient

The [quick start](#quick-start) exercises a complete mock request. After
`generateText` returns, inspect the recorded request before freeing the mock.

```zig
const req = mock.lastRequest().?;
try std.testing.expectEqualStrings("POST", req.method.toString());
```

## Recent Changes

### v0.2.0 (Current Fork)

- **HTTP Client Interface**: Standardized `HttpClient` type across all providers with vtable-based polymorphism
- **MockHttpClient**: Added mock HTTP client for testing without network calls
- **Memory Safety**: Improved allocator passing to `getHeaders()` functions
- **Google/Vertex HTTP**: Implemented full HTTP layer for Google and Vertex providers (language, embedding, image models)
- **Response Types**: Added proper response parsing types for Google and Vertex APIs
- **Anthropic API**: Updated to API version `2023-06-01`
- **Compliance Tests**: Added comprehensive tests for OpenAI, Anthropic, Azure, Google, and Vertex providers

## Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

1. Fork the repository
2. Create your feature branch (`git checkout -b feature/amazing-feature`)
3. Commit your changes (`git commit -m 'Add some amazing feature'`)
4. Push to the branch (`git push origin feature/amazing-feature`)
5. Open a Pull Request

## License

MIT License
