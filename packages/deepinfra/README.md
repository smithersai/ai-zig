# DeepInfra

Use `provider.languageModel(model_id)` for chat and
`provider.embeddingModel(model_id)` for embeddings. Both use
`https://api.deepinfra.com/v1/openai` as their default API root.

## Migrate from the removed singleton

Replace calls to `deepinfra.deepinfra()` with a provider owned by your
application. `var provider = deepinfra.createDeepInfra(allocator);` constructs
a value. Use `&provider` where a pointer is required and
`defer provider.deinit();` in the owning scope. The provider must stay at a
stable address while its `asProvider()` interface is in use. Its `deinit()`
releases models allocated through that interface.

For requests, use `createDeepInfraWithSettings` to inject an HTTP client.
A missing client gives `error.NoHttpClient`. An explicit `api_key` takes
precedence over `DEEPINFRA_API_KEY`. The [settings](src/deepinfra-provider.zig)
also accept `base_url` and `headers`. Keep the client and header map alive
through each request.

## Check an override offline

Set `provider=deepinfra` and follow the [provider example instructions](../openai-compatible/README.md#run-a-provider-example).
This test verifies that the provider sends the configured header to a custom
chat endpoint. The test helper generates a single fixed prompt.

```zig
const std = @import("std");
const utils = @import("provider-utils");
const deepinfra = @import("deepinfra");

test "DeepInfra custom endpoint" {
    var mock = utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"choices":[{"message":{"content":"Hi"}}]}
    });
    var headers = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer headers.deinit();
    try headers.put("X-Team", "docs");
    var provider = deepinfra.createDeepInfraWithSettings(std.testing.allocator, .{
        .base_url = "https://fixture.invalid/v1",
        .api_key = "fixture-key",
        .headers = headers,
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();

    try utils.provider_testing.generate(provider.asProvider(), "fixture");
    const request = mock.lastRequest().?;
    try std.testing.expectEqualStrings("https://fixture.invalid/v1/chat/completions", request.url);
    try std.testing.expectEqualStrings("docs", request.header("X-Team").?);
}
```
