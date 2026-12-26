# Cerebras

Use `provider.languageModel(model_id)` for chat, or pass `provider.asProvider()`
to code that accepts a `ProviderV3`. Other model types return `.no_such_model`.

## Check a chat request offline

Set `provider=cerebras` and follow the [provider example instructions](../openai-compatible/README.md#run-a-provider-example).
This test sends a message through the provider interface and checks the destination and bearer token.

```zig
const std = @import("std");
const utils = @import("provider-utils");
const cerebras = @import("cerebras");

test "Cerebras chat request" {
    var mock = utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"choices":[{"message":{"content":"Hi"}}]}
    });
    var provider = cerebras.createCerebrasWithSettings(std.testing.allocator, .{
        .api_key = "fixture-key",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();

    try utils.provider_testing.generate(provider.asProvider(), "fixture");
    const request = mock.lastRequest().?;
    try std.testing.expectEqualStrings("https://api.cerebras.ai/v1/chat/completions", request.url);
    try std.testing.expectEqualStrings("Bearer fixture-key", request.header("Authorization").?);
}
```

For an application, inject your HTTP client and call `doGenerate` on the
language model. The test helper uses `std.testing.allocator` and a fixed prompt.
`createCerebras(allocator)` leaves the client unset, so a request will fail with
`error.NoHttpClient`. In [CerebrasProviderSettings](src/cerebras-provider.zig),
`api_key` takes precedence over `CEREBRAS_API_KEY`. Supply `headers` for extra
request headers and `base_url` to change the API root. Keep settings and client
alive through every call. Models from `asProvider()` expire at `provider.deinit()`.
