const std = @import("std");
const provider_v3 = @import("provider").provider;
const lm = @import("provider").language_model;
const provider_utils = @import("provider-utils");

const config_mod = @import("anthropic-config.zig");
const messages_model = @import("anthropic-messages-language-model.zig");

/// Anthropic Provider settings
pub const AnthropicProviderSettings = struct {
    /// Base URL for the Anthropic API calls
    base_url: ?[]const u8 = null,

    /// API key for authenticating requests
    api_key: ?[]const u8 = null,

    /// Custom headers to include in the requests
    headers: ?std.StringHashMap([]const u8) = null,

    /// Provider name (overrides the `anthropic.messages` default name)
    name: ?[]const u8 = null,

    /// HTTP client for making requests
    http_client: ?provider_utils.HttpClient = null,

    /// ID generator function
    generate_id: ?*const fn () []const u8 = null,
};

/// Anthropic Provider
pub const AnthropicProvider = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// Models handed out through `asProvider`, freed by `deinit`
    owned_models: provider_utils.OwnedModels = .{},
    settings: AnthropicProviderSettings,
    config: config_mod.AnthropicConfig,

    pub const specification_version = "v3";

    /// Create a new Anthropic provider
    pub fn init(allocator: std.mem.Allocator, settings: AnthropicProviderSettings) Self {
        const base_url = settings.base_url orelse getBaseUrlFromEnv() orelse config_mod.default_base_url;
        const provider_name = settings.name orelse "anthropic.messages";

        return .{
            .allocator = allocator,
            .settings = settings,
            .config = .{
                .provider = provider_name,
                .base_url = base_url,
                .headers_fn = getHeadersFn,
                .api_key = settings.api_key,
                .headers = settings.headers,
                .http_client = settings.http_client,
                .generate_id = settings.generate_id,
            },
        };
    }

    /// Deinitialize the provider
    pub fn deinit(self: *Self) void {
        self.owned_models.deinit();
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        return self.config.provider;
    }

    // -- Language Models --

    /// Create a messages language model
    pub fn messages(self: *Self, model_id: []const u8) messages_model.AnthropicMessagesLanguageModel {
        return messages_model.AnthropicMessagesLanguageModel.init(self.allocator, model_id, self.config);
    }

    /// Create a chat language model (alias for messages)
    pub fn chat(self: *Self, model_id: []const u8) messages_model.AnthropicMessagesLanguageModel {
        return self.messages(model_id);
    }

    /// Create a language model (alias for messages)
    pub fn languageModel(self: *Self, model_id: []const u8) messages_model.AnthropicMessagesLanguageModel {
        return self.messages(model_id);
    }

    // -- ProviderV3 Interface --

    /// Convert to ProviderV3 interface
    pub fn asProvider(self: *Self) provider_v3.ProviderV3 {
        return .{
            .vtable = &vtable,
            .impl = self,
        };
    }

    const vtable = provider_v3.ProviderV3.VTable{
        .languageModel = languageModelVtable,
        .embeddingModel = embeddingModelVtable,
        .imageModel = imageModelVtable,
        .supports_speech = false,
        .supports_transcription = false,
        .speechModel = speechModelVtable,
        .transcriptionModel = transcriptionModelVtable,
    };

    fn languageModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.LanguageModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.owned_models.add(self.allocator, self.messages(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asLanguageModel() };
    }

    fn embeddingModelVtable(_: *anyopaque, model_id: []const u8) provider_v3.EmbeddingModelResult {
        _ = model_id;
        return .{ .failure = error.NoSuchModel };
    }

    fn imageModelVtable(_: *anyopaque, model_id: []const u8) provider_v3.ImageModelResult {
        _ = model_id;
        return .{ .failure = error.NoSuchModel };
    }

    fn speechModelVtable(_: *anyopaque, model_id: []const u8) provider_v3.SpeechModelResult {
        _ = model_id;
        return .{ .failure = error.NoSuchModel };
    }

    fn transcriptionModelVtable(_: *anyopaque, model_id: []const u8) provider_v3.TranscriptionModelResult {
        _ = model_id;
        return .{ .failure = error.NoSuchModel };
    }
};

/// Get base URL from environment
fn getBaseUrlFromEnv() ?[]const u8 {
    return getenv("ANTHROPIC_BASE_URL");
}

/// Get API key from environment
fn getApiKeyFromEnv() ?[]const u8 {
    return getenv("ANTHROPIC_API_KEY");
}

/// Headers function for config
fn getHeadersFn(config: *const config_mod.AnthropicConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
    var headers = std.StringHashMap([]const u8).init(allocator);
    errdefer headers.deinit();

    // Add API key header
    if (config.api_key orelse getApiKeyFromEnv()) |api_key| {
        try headers.put("x-api-key", api_key);
    }

    // Add Anthropic version header
    try headers.put("anthropic-version", config_mod.anthropic_version);

    // Add content-type
    try headers.put("Content-Type", "application/json");

    if (config.headers) |extra| try provider_utils.mergeHeaders(&headers, extra);
    return headers;
}

/// Create a new Anthropic provider with default settings
pub fn createAnthropic(allocator: std.mem.Allocator) AnthropicProvider {
    return AnthropicProvider.init(allocator, .{});
}

/// Create a new Anthropic provider with custom settings
pub fn createAnthropicWithSettings(allocator: std.mem.Allocator, settings: AnthropicProviderSettings) AnthropicProvider {
    return AnthropicProvider.init(allocator, settings);
}

test "AnthropicProvider basic" {
    const allocator = std.testing.allocator;

    var provider = createAnthropic(allocator);
    defer provider.deinit();

    try std.testing.expectEqualStrings("anthropic.messages", provider.getProvider());
}

test "AnthropicProvider with custom settings" {
    const allocator = std.testing.allocator;

    var provider = createAnthropicWithSettings(allocator, .{
        .base_url = "https://custom.anthropic.com/v1",
        .name = "custom-anthropic",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("custom-anthropic", provider.getProvider());
}

test "AnthropicProvider messages model" {
    const allocator = std.testing.allocator;

    var provider = createAnthropic(allocator);
    defer provider.deinit();

    const model = provider.messages("claude-sonnet-4-5");
    try std.testing.expectEqualStrings("claude-sonnet-4-5", model.getModelId());
}

const getenv = @import("provider").getenv;

test "requests use the configured API key and headers" {
    try provider_utils.provider_testing.expectConfiguredHeaders(createAnthropicWithSettings,
        \\{"type":"message","id":"msg_1","model":"served","role":"assistant","content":[{"type":"text","text":"Hi"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":1}}
    , "x-api-key", "configured-key");
}

test "streaming delivers split text, tool calls and the finish reason" {
    try provider_utils.provider_testing.expectWeatherStream(createAnthropicWithSettings, &.{
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg",
        "_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"served\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":3,\"output_tokens\":1,\"service_tier\":\"standard\"}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"He",
        "llo\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tool_1\",\"name\":\"weather\",\"input\":{}}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"city\\\":\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"",
        "Oslo\\\"}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":9}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    });
}
