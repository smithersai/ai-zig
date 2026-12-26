# Fireworks AI

`provider.chatModel(model_id)` and `provider.languageModel(model_id)` select
the same chat adapter. Use `provider.embeddingModel(model_id)` for vectors.
Image, speech and transcription requests through `asProvider()` return
`.failure = error.NoSuchModel`.

## Check an embedding offline

Set `provider=fireworks` and follow the [provider example instructions](../openai-compatible/README.md#run-a-provider-example).
The test checks the endpoint and the vector returned for one input.

```zig
const std = @import("std");
const fireworks = @import("fireworks");
const utils = @import("provider-utils");
const Result = @import("provider").embedding_model.EmbeddingModelV3.EmbedResult;

fn receive(ctx: ?*anyopaque, result: Result) void {
    const out: *?Result = @ptrCast(@alignCast(ctx.?));
    out.* = result;
}

test "Fireworks embedding" {
    var mock = utils.MockHttpClient.init(std.testing.allocator);
    defer mock.deinit();
    mock.setResponse(.{ .body =
        \\{"data":[{"index":0,"embedding":[0.5,-0.25]}]}
    });
    var provider = fireworks.createFireworksWithSettings(std.testing.allocator, .{
        .api_key = "fixture-key",
        .http_client = mock.asInterface(),
    });
    defer provider.deinit();

    var model = provider.embeddingModel("fixture");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var reply: ?Result = null;
    model.doEmbed(.{ .values = &.{"hello"} }, arena.allocator(), receive, &reply);
    const response = switch (reply.?) {
        .success => |value| value,
        .failure => |err| return err,
    };
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.25 }, response.embeddings[0]);
    try std.testing.expectEqualStrings("https://api.fireworks.ai/inference/v1/embeddings", mock.lastRequest().?.url);
}
```

Use the vectors before releasing the result arena. For a live request, pass
an HTTP client in [FireworksProviderSettings](src/fireworks-provider.zig)
and use a model ID served by your deployment. `createFireworks(allocator)`
leaves the client unset, which gives `error.NoHttpClient` on a request.
`api_key` takes precedence over `FIREWORKS_API_KEY`. Override `base_url` with
the API root, omitting the operation path. The [shared adapter](../openai-compatible/README.md#configure-requests)
explains header precedence and failure diagnostics.
