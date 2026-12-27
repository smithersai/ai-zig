const std = @import("std");
const provider_v3 = @import("provider").provider;
const lm = @import("provider").language_model;
const provider_utils = @import("provider-utils");
const HttpClient = provider_utils.HttpClient;

const config_mod = @import("azure-config.zig");

// Import OpenAI models (Azure reuses them)
const openai_chat = @import("openai").chat;
const openai_embed = @import("openai").embedding;
const openai_image = @import("openai").image;
const openai_speech = @import("openai").speech;
const openai_transcription = @import("openai").transcription;
const openai_config = @import("openai").config;

/// Azure OpenAI Provider settings
pub const AzureOpenAIProviderSettings = struct {
    /// Azure resource name (used if baseURL not provided)
    resource_name: ?[]const u8 = null,

    /// Base URL for API calls (overrides resource_name)
    base_url: ?[]const u8 = null,

    /// API key for authentication
    api_key: ?[]const u8 = null,

    /// Custom headers
    headers: ?std.StringHashMap([]const u8) = null,

    /// API version (defaults to "v1")
    api_version: ?[]const u8 = null,

    /// Use deployment-based URLs
    use_deployment_based_urls: ?bool = null,

    /// HTTP client
    http_client: ?HttpClient = null,

    /// ID generator function
    generate_id: ?*const fn () []const u8 = null,
};

/// Azure OpenAI Provider
pub const AzureOpenAIProvider = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// Models handed out through `asProvider`, freed by `deinit`
    owned_models: provider_utils.OwnedModels = .{},
    settings: AzureOpenAIProviderSettings,
    /// Base URL built from the resource name, freed by `deinit`
    owned_base_url: ?[]const u8 = null,
    config: config_mod.AzureOpenAIConfig,

    pub const specification_version = "v3";

    /// Create a new Azure OpenAI provider
    pub fn init(allocator: std.mem.Allocator, settings: AzureOpenAIProviderSettings) Self {
        // Build base URL
        const owned_base_url: ?[]const u8 = if (settings.base_url != null) null else blk: {
            const resource_name = settings.resource_name orelse getResourceNameFromEnv() orelse "default";
            break :blk config_mod.buildBaseUrlFromResourceName(allocator, resource_name) catch null;
        };
        const base_url = settings.base_url orelse owned_base_url orelse "https://azure.openai.com/openai";

        return .{
            .allocator = allocator,
            .settings = settings,
            .owned_base_url = owned_base_url,
            .config = .{
                .provider = "azure",
                .base_url = base_url,
                .api_version = settings.api_version orelse "v1",
                .use_deployment_based_urls = settings.use_deployment_based_urls orelse false,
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
        if (self.owned_base_url) |url| self.allocator.free(url);
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        _ = self;
        return "azure";
    }

    // -- Language Models --

    /// Create a chat language model
    pub fn chat(self: *Self, deployment_id: []const u8) openai_chat.OpenAIChatLanguageModel {
        return openai_chat.OpenAIChatLanguageModel.init(
            self.allocator,
            deployment_id,
            self.buildOpenAIConfig("azure.chat"),
        );
    }

    /// Create a language model (alias for responses)
    pub fn languageModel(self: *Self, deployment_id: []const u8) openai_chat.OpenAIChatLanguageModel {
        return self.chat(deployment_id);
    }

    // -- Embedding Models --

    /// Create an embedding model
    pub fn embeddingModel(self: *Self, deployment_id: []const u8) openai_embed.OpenAIEmbeddingModel {
        return openai_embed.OpenAIEmbeddingModel.init(
            self.allocator,
            deployment_id,
            self.buildOpenAIConfig("azure.embeddings"),
        );
    }

    /// Create an embedding model (alias)
    pub fn embedding(self: *Self, deployment_id: []const u8) openai_embed.OpenAIEmbeddingModel {
        return self.embeddingModel(deployment_id);
    }

    /// Create a text embedding model (deprecated alias)
    pub fn textEmbedding(self: *Self, deployment_id: []const u8) openai_embed.OpenAIEmbeddingModel {
        return self.embeddingModel(deployment_id);
    }

    /// Create a text embedding model (deprecated alias)
    pub fn textEmbeddingModel(self: *Self, deployment_id: []const u8) openai_embed.OpenAIEmbeddingModel {
        return self.embeddingModel(deployment_id);
    }

    // -- Image Models --

    /// Create an image model
    pub fn imageModel(self: *Self, deployment_id: []const u8) openai_image.OpenAIImageModel {
        return openai_image.OpenAIImageModel.init(
            self.allocator,
            deployment_id,
            self.buildOpenAIConfig("azure.image"),
        );
    }

    /// Create an image model (alias)
    pub fn image(self: *Self, deployment_id: []const u8) openai_image.OpenAIImageModel {
        return self.imageModel(deployment_id);
    }

    // -- Speech Models --

    /// Create a speech model
    pub fn speechModel(self: *Self, deployment_id: []const u8) openai_speech.OpenAISpeechModel {
        return openai_speech.OpenAISpeechModel.init(
            self.allocator,
            deployment_id,
            self.buildOpenAIConfig("azure.speech"),
        );
    }

    /// Create a speech model (alias)
    pub fn speech(self: *Self, deployment_id: []const u8) openai_speech.OpenAISpeechModel {
        return self.speechModel(deployment_id);
    }

    // -- Transcription Models --

    /// Create a transcription model
    pub fn transcriptionModel(self: *Self, deployment_id: []const u8) openai_transcription.OpenAITranscriptionModel {
        return openai_transcription.OpenAITranscriptionModel.init(
            self.allocator,
            deployment_id,
            self.buildOpenAIConfig("azure.transcription"),
        );
    }

    /// Create a transcription model (alias)
    pub fn transcription(self: *Self, deployment_id: []const u8) openai_transcription.OpenAITranscriptionModel {
        return self.transcriptionModel(deployment_id);
    }

    /// Build OpenAI config for models
    fn buildOpenAIConfig(self: *Self, provider_name: []const u8) openai_config.OpenAIConfig {
        return .{
            .provider = provider_name,
            .base_url = self.config.base_url,
            .build_url_fn = buildOpenAIUrl,
            .api_version = self.config.api_version,
            .use_deployment_based_urls = self.config.use_deployment_based_urls,
            .headers_fn = getOpenAIHeadersFn,
            .api_key = self.config.api_key,
            .headers = self.config.headers,
            .http_client = self.config.http_client,
            .generate_id = self.config.generate_id,
        };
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
        .speechModel = speechModelVtable,
        .transcriptionModel = transcriptionModelVtable,
    };

    fn languageModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.LanguageModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.owned_models.add(self.allocator, self.languageModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asLanguageModel() };
    }

    fn embeddingModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.EmbeddingModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.owned_models.add(self.allocator, self.embeddingModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asEmbeddingModel() };
    }

    fn imageModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.ImageModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.owned_models.add(self.allocator, self.imageModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asImageModel() };
    }

    fn speechModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.SpeechModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.owned_models.add(self.allocator, self.speechModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asSpeechModel() };
    }

    fn transcriptionModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.TranscriptionModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.owned_models.add(self.allocator, self.transcriptionModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asTranscriptionModel() };
    }
};

/// Get resource name from environment
fn getResourceNameFromEnv() ?[]const u8 {
    return getenv("AZURE_RESOURCE_NAME");
}

/// Get API key from environment
fn getApiKeyFromEnv() ?[]const u8 {
    return getenv("AZURE_API_KEY");
}

/// Headers function for Azure config.
/// Caller owns the returned HashMap and must call deinit() when done.
fn getHeadersFn(config: *const config_mod.AzureOpenAIConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
    var headers = std.StringHashMap([]const u8).init(allocator);
    errdefer headers.deinit();

    // Add API key header
    if (config.api_key orelse getApiKeyFromEnv()) |api_key| {
        try headers.put("api-key", api_key);
    }

    // Add content-type
    try headers.put("Content-Type", "application/json");

    if (config.headers) |extra| try provider_utils.mergeHeaders(&headers, extra);
    return headers;
}

/// URL function for OpenAI config (used by models)
fn buildOpenAIUrl(config: *const openai_config.OpenAIConfig, allocator: std.mem.Allocator, path: []const u8, model_id: []const u8) error{OutOfMemory}![]u8 {
    return config_mod.buildAzureUrl(allocator, &.{
        .base_url = config.base_url,
        .api_version = config.api_version orelse "v1",
        .use_deployment_based_urls = config.use_deployment_based_urls,
    }, path, model_id);
}

/// Headers function for OpenAI config (used by models)
fn getOpenAIHeadersFn(config: *const openai_config.OpenAIConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
    var headers = std.StringHashMap([]const u8).init(allocator);
    errdefer headers.deinit();

    // Add API key header (Azure uses api-key instead of Authorization)
    if (config.api_key orelse getApiKeyFromEnv()) |api_key| {
        try headers.put("api-key", api_key);
    }

    // Add content-type
    try headers.put("Content-Type", "application/json");

    return headers;
}

/// Create a new Azure OpenAI provider with default settings
pub fn createAzure(allocator: std.mem.Allocator) AzureOpenAIProvider {
    return AzureOpenAIProvider.init(allocator, .{});
}

/// Create a new Azure OpenAI provider with custom settings
pub fn createAzureWithSettings(
    allocator: std.mem.Allocator,
    settings: AzureOpenAIProviderSettings,
) AzureOpenAIProvider {
    return AzureOpenAIProvider.init(allocator, settings);
}

test "AzureOpenAIProviderSettings defaults" {
    const settings = AzureOpenAIProviderSettings{};

    try std.testing.expectEqual(null, settings.resource_name);
    try std.testing.expectEqual(null, settings.base_url);
    try std.testing.expectEqual(null, settings.api_key);
    try std.testing.expectEqual(null, settings.headers);
    try std.testing.expectEqual(null, settings.api_version);
    try std.testing.expectEqual(null, settings.use_deployment_based_urls);
    try std.testing.expectEqual(null, settings.http_client);
    try std.testing.expectEqual(null, settings.generate_id);
}

test "AzureOpenAIProviderSettings custom values" {
    const settings = AzureOpenAIProviderSettings{
        .resource_name = "myresource",
        .base_url = "https://custom.openai.azure.com/openai",
        .api_key = "test-key",
        .api_version = "2024-03-01-preview",
        .use_deployment_based_urls = true,
    };

    try std.testing.expectEqualStrings("myresource", settings.resource_name.?);
    try std.testing.expectEqualStrings("https://custom.openai.azure.com/openai", settings.base_url.?);
    try std.testing.expectEqualStrings("test-key", settings.api_key.?);
    try std.testing.expectEqualStrings("2024-03-01-preview", settings.api_version.?);
    try std.testing.expectEqual(true, settings.use_deployment_based_urls.?);
}

test "AzureOpenAIProvider basic" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("azure", provider.getProvider());
}

test "AzureOpenAIProvider with default settings" {
    const allocator = std.testing.allocator;

    var provider = createAzure(allocator);
    defer provider.deinit();

    try std.testing.expectEqualStrings("azure", provider.getProvider());
    try std.testing.expectEqualStrings("v1", provider.config.api_version);
    try std.testing.expectEqual(false, provider.config.use_deployment_based_urls);
}

test "AzureOpenAIProvider with resource name" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .resource_name = "myresource",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("azure", provider.getProvider());
}

test "AzureOpenAIProvider with custom base_url overrides resource_name" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .resource_name = "ignored-resource",
        .base_url = "https://custom.openai.azure.com/openai",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("https://custom.openai.azure.com/openai", provider.config.base_url);
}

test "AzureOpenAIProvider with custom api_version" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
        .api_version = "2024-03-01-preview",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("2024-03-01-preview", provider.config.api_version);
}

test "AzureOpenAIProvider with deployment-based URLs" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
        .use_deployment_based_urls = true,
    });
    defer provider.deinit();

    try std.testing.expectEqual(true, provider.config.use_deployment_based_urls);
}

test "AzureOpenAIProvider specification version" {
    try std.testing.expectEqualStrings("v3", AzureOpenAIProvider.specification_version);
}

test "AzureOpenAIProvider chat model" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.chat("gpt-4");
    try std.testing.expectEqualStrings("gpt-4", model.getModelId());
}

test "AzureOpenAIProvider languageModel alias" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.languageModel("gpt-4-turbo");
    try std.testing.expectEqualStrings("gpt-4-turbo", model.getModelId());
}

test "AzureOpenAIProvider embedding model" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.embeddingModel("text-embedding-ada-002");
    try std.testing.expectEqualStrings("text-embedding-ada-002", model.getModelId());
}

test "AzureOpenAIProvider embedding alias" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.embedding("text-embedding-3-small");
    try std.testing.expectEqualStrings("text-embedding-3-small", model.getModelId());
}

test "AzureOpenAIProvider textEmbedding deprecated alias" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.textEmbedding("text-embedding-3-large");
    try std.testing.expectEqualStrings("text-embedding-3-large", model.getModelId());
}

test "AzureOpenAIProvider textEmbeddingModel deprecated alias" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.textEmbeddingModel("text-embedding-ada-002");
    try std.testing.expectEqualStrings("text-embedding-ada-002", model.getModelId());
}

test "AzureOpenAIProvider image model" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.imageModel("dall-e-3");
    try std.testing.expectEqualStrings("dall-e-3", model.getModelId());
}

test "AzureOpenAIProvider image alias" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.image("dall-e-2");
    try std.testing.expectEqualStrings("dall-e-2", model.getModelId());
}

test "AzureOpenAIProvider speech model" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.speech("tts-1");
    try std.testing.expectEqualStrings("tts-1", model.getModelId());
}

test "AzureOpenAIProvider transcription model" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const model = provider.transcription("whisper-1");
    try std.testing.expectEqualStrings("whisper-1", model.getModelId());
}

test "AzureOpenAIProvider multiple models from same provider" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const chat_model = provider.chat("gpt-4");
    const embed_model = provider.embeddingModel("text-embedding-ada-002");
    const image_model = provider.imageModel("dall-e-3");

    try std.testing.expectEqualStrings("gpt-4", chat_model.getModelId());
    try std.testing.expectEqualStrings("text-embedding-ada-002", embed_model.getModelId());
    try std.testing.expectEqualStrings("dall-e-3", image_model.getModelId());
}

test "AzureOpenAIProvider models with deployment names" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
        .use_deployment_based_urls = true,
    });
    defer provider.deinit();

    // Test with deployment names instead of model IDs
    const chat_model = provider.chat("my-gpt4-deployment");
    const embed_model = provider.embeddingModel("my-embedding-deployment");

    try std.testing.expectEqualStrings("my-gpt4-deployment", chat_model.getModelId());
    try std.testing.expectEqualStrings("my-embedding-deployment", embed_model.getModelId());
}

test "AzureOpenAIProvider buildOpenAIConfig" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const config = provider.buildOpenAIConfig("azure.test");
    try std.testing.expectEqualStrings("azure.test", config.provider);
    try std.testing.expectEqualStrings("https://myresource.openai.azure.com/openai", config.base_url);
}

test "createAzure helper function" {
    const allocator = std.testing.allocator;

    var provider = createAzure(allocator);
    defer provider.deinit();

    try std.testing.expectEqualStrings("azure", provider.getProvider());
}

test "createAzureWithSettings helper function" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://test.openai.azure.com/openai",
        .api_version = "2024-02-15-preview",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("azure", provider.getProvider());
    try std.testing.expectEqualStrings("2024-02-15-preview", provider.config.api_version);
}

test "AzureOpenAIProvider asProvider interface" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    const provider_interface = provider.asProvider();

    // Test language model through interface
    const lang_result = provider_interface.languageModel("gpt-4");
    try std.testing.expectEqual(@as(@TypeOf(lang_result), provider_v3.LanguageModelResult{ .success = lang_result.success }), lang_result);

    // Test embedding model through interface
    const embed_result = provider_interface.embeddingModel("text-embedding-ada-002");
    try std.testing.expectEqual(@as(@TypeOf(embed_result), provider_v3.EmbeddingModelResult{ .success = embed_result.success }), embed_result);

    // Test image model through interface
    const image_result = provider_interface.imageModel("dall-e-3");
    try std.testing.expectEqual(@as(@TypeOf(image_result), provider_v3.ImageModelResult{ .success = image_result.success }), image_result);

    // Test speech model through interface
    const speech_result = provider_interface.speechModel("tts-1");
    try std.testing.expectEqual(@as(@TypeOf(speech_result), provider_v3.SpeechModelResult{ .success = speech_result.success }), speech_result);

    // Test transcription model through interface
    const transcription_result = provider_interface.transcriptionModel("whisper-1");
    try std.testing.expectEqual(@as(@TypeOf(transcription_result), provider_v3.TranscriptionModelResult{ .success = transcription_result.success }), transcription_result);
}

test "AzureOpenAIProvider config propagation" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://custom.openai.azure.com/openai",
        .api_version = "2024-03-01-preview",
        .use_deployment_based_urls = true,
    });
    defer provider.deinit();

    // Verify config is properly initialized
    try std.testing.expectEqualStrings("azure", provider.config.provider);
    try std.testing.expectEqualStrings("https://custom.openai.azure.com/openai", provider.config.base_url);
    try std.testing.expectEqualStrings("2024-03-01-preview", provider.config.api_version);
    try std.testing.expectEqual(true, provider.config.use_deployment_based_urls);
}

test "AzureOpenAIProvider allocator usage" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    // Verify allocator is stored correctly
    try std.testing.expectEqual(allocator, provider.allocator);
}

test "AzureOpenAIProvider deinit safety" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });

    // Call deinit multiple times should be safe
    provider.deinit();
    provider.deinit();
}

test "AzureOpenAIProvider different API versions" {
    const allocator = std.testing.allocator;

    // Test with various API versions
    const versions = [_][]const u8{
        "v1",
        "2023-05-15",
        "2024-02-15-preview",
        "2024-03-01-preview",
        "2024-05-01-preview",
    };

    for (versions) |version| {
        var provider = createAzureWithSettings(allocator, .{
            .base_url = "https://myresource.openai.azure.com/openai",
            .api_version = version,
        });
        defer provider.deinit();

        try std.testing.expectEqualStrings(version, provider.config.api_version);
    }
}

test "AzureOpenAIProvider empty deployment ID" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    // Test with empty deployment ID
    const model = provider.chat("");
    try std.testing.expectEqualStrings("", model.getModelId());
}

test "AzureOpenAIProvider long deployment ID" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    // Test with very long deployment ID
    const long_id = "this-is-a-very-long-deployment-id-with-many-characters-and-dashes-1234567890";
    const model = provider.chat(long_id);
    try std.testing.expectEqualStrings(long_id, model.getModelId());
}

test "AzureOpenAIProvider model factory methods return correct types" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    // Verify each factory method returns the expected model type
    _ = provider.chat("gpt-4");
    _ = provider.languageModel("gpt-4");
    _ = provider.embeddingModel("text-embedding-ada-002");
    _ = provider.embedding("text-embedding-ada-002");
    _ = provider.textEmbedding("text-embedding-ada-002");
    _ = provider.textEmbeddingModel("text-embedding-ada-002");
    _ = provider.imageModel("dall-e-3");
    _ = provider.image("dall-e-3");
    _ = provider.speech("tts-1");
    _ = provider.transcription("whisper-1");
}

test "Azure headers include Content-Type" {
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    var headers = try getHeadersFn(&provider.config, allocator);
    defer headers.deinit();

    try std.testing.expect(headers.get("Content-Type") != null);
    try std.testing.expectEqualStrings("application/json", headers.get("Content-Type").?);
}

test "Azure uses api-key header format" {
    // Azure uses api-key header instead of Authorization: Bearer
    // This is verified by the getHeadersFn implementation
    const allocator = std.testing.allocator;

    var provider = createAzureWithSettings(allocator, .{
        .base_url = "https://myresource.openai.azure.com/openai",
    });
    defer provider.deinit();

    var headers = try getOpenAIHeadersFn(&provider.buildOpenAIConfig("azure.chat"), allocator);
    defer headers.deinit();

    // Content-Type should be present
    try std.testing.expect(headers.get("Content-Type") != null);
    // Authorization header should NOT be present (Azure uses api-key)
    try std.testing.expect(headers.get("Authorization") == null);
}

test "Azure config URL construction" {
    const allocator = std.testing.allocator;

    const url = try config_mod.buildBaseUrlFromResourceName(allocator, "myresource");
    defer allocator.free(url);

    try std.testing.expectEqualStrings("https://myresource.openai.azure.com/openai", url);
}

const getenv = @import("provider").getenv;

test "requests use the configured URL style, API version, key and headers" {
    const cases = [_]struct { settings: AzureOpenAIProviderSettings, url: []const u8 }{
        .{
            .settings = .{ .resource_name = "team" },
            .url = "https://team.openai.azure.com/openai/v1/chat/completions?api-version=v1",
        },
        .{
            .settings = .{ .resource_name = "team", .api_version = "2024-10-21", .use_deployment_based_urls = true },
            .url = "https://team.openai.azure.com/openai/deployments/deployment-1/chat/completions?api-version=2024-10-21",
        },
        .{
            .settings = .{ .base_url = "https://proxy.invalid/openai/v1" },
            .url = "https://proxy.invalid/openai/v1/chat/completions?api-version=v1",
        },
    };
    var headers = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer headers.deinit();
    try headers.put("X-Team", "docs");
    for (cases) |case| {
        var client = provider_utils.MockHttpClient.init(std.testing.allocator);
        defer client.deinit();
        client.setResponse(.{ .body =
            \\{"id":"r1","object":"chat.completion","created":1,"model":"served","choices":[{"index":0,"message":{"role":"assistant","content":"Hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}}
        });
        var settings = case.settings;
        settings.api_key = "configured-key";
        settings.headers = headers;
        settings.http_client = client.asInterface();
        var provider = createAzureWithSettings(std.testing.allocator, settings);
        defer provider.deinit();
        try provider_utils.provider_testing.generate(provider.asProvider(), "deployment-1");

        const request = client.lastRequest() orelse return error.NoRequest;
        try std.testing.expectEqualStrings(case.url, request.url);
        try std.testing.expectEqualStrings("configured-key", request.header("api-key") orelse return error.NoApiKey);
        try std.testing.expectEqualStrings("docs", request.header("X-Team") orelse return error.NoCustomHeader);
    }
}

test "Azure model configs preserve deployment URLs and custom headers" {
    var extra = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer extra.deinit();
    try extra.put("X-Team", "docs");

    var provider = createAzureWithSettings(std.testing.allocator, .{
        .resource_name = "team",
        .api_key = "configured-key",
        .headers = extra,
        .api_version = "2024-10-21",
        .use_deployment_based_urls = true,
    });
    defer provider.deinit();
    const configs = [_]openai_config.OpenAIConfig{
        provider.embeddingModel("d").config, provider.imageModel("d").config,
        provider.speechModel("d").config,    provider.transcriptionModel("d").config,
    };
    for (configs) |config| {
        var headers = try config.getHeaders(std.testing.allocator);
        defer headers.deinit();
        try std.testing.expectEqualStrings("docs", headers.get("X-Team") orelse return error.NoCustomHeader);

        const url = try config.buildUrl(std.testing.allocator, "/path", "d");
        defer std.testing.allocator.free(url);
        try std.testing.expectEqualStrings("https://team.openai.azure.com/openai/deployments/d/path?api-version=2024-10-21", url);
    }
}

test "a provider whose base URL could not be allocated deinitializes" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var provider = createAzureWithSettings(failing.allocator(), .{ .resource_name = "team" });
    provider.deinit();
}
