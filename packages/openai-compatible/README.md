# OpenAI-compatible chat and embeddings

Use `OpenAICompatibleChatLanguageModel.init(allocator, model_id, config)` for
`doGenerate` or `OpenAICompatibleEmbeddingModel.init(allocator, model_id, config)`
for `doEmbed`. Pass the API root as `base_url` without a trailing slash. The
models append `/chat/completions` and `/embeddings` respectively.

## Check a direct request offline

Save this test as `provider_test.zig` at the repository root. It checks the
embedding response and the bearer header recorded by a fake client.

```zig
const std = @import("std");
const compat = @import("openai-compatible");
const utils = @import("provider-utils");
const Result = @import("provider").embedding_model.EmbeddingModelV3.EmbedResult;

fn receive(ctx: ?*anyopaque, result: Result) void {
    const out: *?Result = @ptrCast(@alignCast(ctx.?));
    out.* = result;
}

test "direct embedding" {
    var mock = utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"data":[{"index":0,"embedding":[0.25,0.75]}]}
    });
    var model = compat.OpenAICompatibleEmbeddingModel.init(std.testing.allocator, "fixture", .{
        .base_url = "https://fixture.invalid/v1",
        .api_key = "fixture-key",
        .http_client = mock.asInterface(),
    });
    var results = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer results.deinit();
    var reply: ?Result = null;
    model.doEmbed(.{ .values = &.{"hello"} }, results.allocator(), receive, &reply);
    const response = switch (reply.?) {
        .success => |value| value,
        .failure => |err| return err,
    };
    try std.testing.expectEqualSlices(f32, &.{ 0.25, 0.75 }, response.embeddings[0]);
    try std.testing.expectEqualStrings("Bearer fixture-key", mock.lastRequest().?.header("Authorization").?);
}
```

Run with Zig 0.17.1 from the repository root.

```sh
zig test -lc --dep provider --dep provider-utils --dep openai-compatible \
  -Mroot=provider_test.zig -Mprovider=packages/provider/src/index.zig \
  --dep provider -Mprovider-utils=packages/provider-utils/src/index.zig \
  --dep provider --dep provider-utils -Mopenai-compatible=packages/openai-compatible/src/index.zig
```

## Configure requests

- With no `headers_fn`, `api_key` sets `Authorization: Bearer <key>`. The direct
  adapter reads no environment variables. With a `headers_fn`, the callback
  handles authentication and returns a new header map for each request.
- `config.headers` overrides defaults by name. Per-call `headers` wins last.
  Matching ignores case. Keep the configuration strings, header map and
  client alive through the call. The result allocator owns the returned data.
- Supply a client that completes its callback before returning. A missing
  client gives `error.NoHttpClient`. For `error.ApiCallError`, pass an
  `error_diagnostic` pointer in the call options to inspect the failure.
  `doStream` reports `error.UnsupportedStreaming`.
- The completions and image generation URL helpers only build URLs. See the
  [exports](src/index.zig) and [transport tests](src/transport-test.zig) for
  the supported model calls.

## Run a provider example

Save the test from [Cerebras](../cerebras/README.md),
[Fireworks](../fireworks/README.md) or [DeepInfra](../deepinfra/README.md) as
`provider_test.zig` at the repository root. Set `provider` to the corresponding
module name (`cerebras`, `fireworks` or `deepinfra`) before running this command.

```sh
zig test -lc --dep provider --dep provider-utils --dep "$provider" \
  -Mroot=provider_test.zig -Mprovider=packages/provider/src/index.zig \
  --dep provider -Mprovider-utils=packages/provider-utils/src/index.zig \
  --dep provider --dep provider-utils -Mopenai-compatible=packages/openai-compatible/src/index.zig \
  --dep provider --dep provider-utils --dep openai-compatible "-M$provider=packages/$provider/src/index.zig"
```
