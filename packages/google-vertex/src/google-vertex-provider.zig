const std = @import("std");
const provider_utils = @import("provider-utils");
const provider_v3 = @import("provider").provider;
const lm = @import("provider").language_model;

const config_mod = @import("google-vertex-config.zig");
const embed_model = @import("google-vertex-embedding-model.zig");
const image_model = @import("google-vertex-image-model.zig");
const options_mod = @import("google-vertex-options.zig");

// Import Google AI language model (Vertex reuses it)
const google_lang_model = @import("google").lang_model;
const google_config = @import("google").config;

/// Google Vertex AI Provider settings
pub const GoogleVertexProviderSettings = struct {
    /// API key for express mode, sent as `x-goog-api-key`. Defaults to `GOOGLE_VERTEX_API_KEY`.
    /// Without a key, requests go to `project` and `location` and need an `Authorization`
    /// header from `headers` or the call options.
    api_key: ?[]const u8 = null,

    /// Google Cloud project ID
    project: ?[]const u8 = null,

    /// Google Cloud region/location
    location: ?[]const u8 = null,

    /// Base URL for API calls (overrides default)
    base_url: ?[]const u8 = null,

    /// Custom headers to include in the requests. They replace headers set by the provider,
    /// and headers in the call options replace them. The map must outlive the provider.
    headers: ?std.StringHashMap([]const u8) = null,

    /// HTTP client for making requests
    http_client: ?provider_utils.HttpClient = null,

    /// ID generator function
    generate_id: ?*const fn () []const u8 = null,
};

/// Google Vertex AI Provider
pub const GoogleVertexProvider = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    settings: GoogleVertexProviderSettings,
    base_url: []const u8,
    owned_base_url: ?[]const u8 = null,
    api_key: ?[]const u8,
    /// Models returned through `asProvider`, along with their IDs
    model_arena: std.heap.ArenaAllocator,

    pub const specification_version = "v3";

    /// Create a new Google Vertex AI provider
    pub fn init(allocator: std.mem.Allocator, settings: GoogleVertexProviderSettings) Self {
        // Get API key from settings or environment
        const api_key = settings.api_key orelse getApiKeyFromEnv();

        // Get project and location
        const project = settings.project orelse getProjectFromEnv() orelse "unknown-project";
        const location = settings.location orelse getLocationFromEnv() orelse "us-central1";

        // Build base URL
        const owned_base_url = if (settings.base_url == null and api_key == null)
            buildDefaultBaseUrl(allocator, project, location) catch null
        else
            null;

        return .{
            .allocator = allocator,
            .settings = settings,
            .base_url = settings.base_url orelse owned_base_url orelse config_mod.express_mode_base_url,
            .owned_base_url = owned_base_url,
            .api_key = api_key,
            .model_arena = .init(allocator),
        };
    }

    /// Free the models returned through `asProvider` and the provider's URL.
    /// Every model borrows from the provider, so stop using them first.
    pub fn deinit(self: *Self) void {
        self.model_arena.deinit();
        self.model_arena = .init(self.allocator);
        if (self.owned_base_url) |url| self.allocator.free(url);
        self.owned_base_url = null;
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        _ = self;
        return "google.vertex";
    }

    // -- Language Models --

    /// Create a language model
    pub fn languageModel(self: *Self, model_id: []const u8) google_lang_model.GoogleGenerativeAILanguageModel {
        return google_lang_model.GoogleGenerativeAILanguageModel.init(
            self.allocator,
            model_id,
            self.buildLanguageModelConfig(),
        );
    }

    /// Build config for language model
    fn buildLanguageModelConfig(self: *Self) google_config.GoogleGenerativeAIConfig {
        var config: google_config.GoogleGenerativeAIConfig = .{
            .provider = "google.vertex.chat",
            .base_url = self.base_url,
            .headers_fn = getHeadersFn,
            .http_client = self.settings.http_client,
            .generate_id = self.settings.generate_id,
        };
        if (comptime google_config_has_credentials) {
            config.api_key = self.api_key;
            config.headers = self.settings.headers;
        }
        return config;
    }

    // -- Embedding Models --

    /// Create an embedding model
    pub fn embeddingModel(self: *Self, model_id: []const u8) embed_model.GoogleVertexEmbeddingModel {
        return embed_model.GoogleVertexEmbeddingModel.init(
            self.allocator,
            model_id,
            self.buildEmbeddingConfig(),
        );
    }

    /// Create an embedding model (deprecated alias)
    pub fn textEmbeddingModel(self: *Self, model_id: []const u8) embed_model.GoogleVertexEmbeddingModel {
        return self.embeddingModel(model_id);
    }

    /// Build config for embedding model
    fn buildEmbeddingConfig(self: *Self) config_mod.GoogleVertexConfig {
        return .{
            .provider = "google.vertex.embedding",
            .base_url = self.base_url,
            .headers_fn = getVertexHeadersFn,
            .api_key = self.api_key,
            .headers = self.settings.headers,
            .http_client = self.settings.http_client,
            .generate_id = self.settings.generate_id,
        };
    }

    // -- Image Models --

    /// Create an image model
    pub fn imageModel(self: *Self, model_id: []const u8) image_model.GoogleVertexImageModel {
        return image_model.GoogleVertexImageModel.init(
            self.allocator,
            model_id,
            self.buildImageConfig(),
        );
    }

    /// Create an image model (alias)
    pub fn image(self: *Self, model_id: []const u8) image_model.GoogleVertexImageModel {
        return self.imageModel(model_id);
    }

    /// Build config for image model
    fn buildImageConfig(self: *Self) config_mod.GoogleVertexConfig {
        return .{
            .provider = "google.vertex.image",
            .base_url = self.base_url,
            .headers_fn = getVertexHeadersFn,
            .api_key = self.api_key,
            .headers = self.settings.headers,
            .http_client = self.settings.http_client,
            .generate_id = self.settings.generate_id,
        };
    }

    // -- ProviderV3 Interface --

    /// Convert to ProviderV3 interface. The provider owns the models it returns and keeps
    /// them until `deinit`, so it must stay at the same address and outlive them.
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

    /// Move a model to provider-owned memory, because its interface keeps a pointer to it
    fn ownModel(self: *Self, model: anytype) error{OutOfMemory}!*@TypeOf(model) {
        const arena = self.model_arena.allocator();
        const owned = try arena.create(@TypeOf(model));
        owned.* = model;
        owned.model_id = try arena.dupe(u8, model.model_id);
        return owned;
    }

    fn languageModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.LanguageModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.ownModel(self.languageModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asLanguageModel() };
    }

    fn embeddingModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.EmbeddingModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.ownModel(self.embeddingModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asEmbeddingModel() };
    }

    fn imageModelVtable(impl: *anyopaque, model_id: []const u8) provider_v3.ImageModelResult {
        const self: *Self = @ptrCast(@alignCast(impl));
        const model = self.ownModel(self.imageModel(model_id)) catch |err| return .{ .failure = err };
        return .{ .success = model.asImageModel() };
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

/// Get API key from environment
fn getApiKeyFromEnv() ?[]const u8 {
    return getenv("GOOGLE_VERTEX_API_KEY");
}

/// Get project from environment
fn getProjectFromEnv() ?[]const u8 {
    return getenv("GOOGLE_VERTEX_PROJECT");
}

/// Get location from environment
fn getLocationFromEnv() ?[]const u8 {
    return getenv("GOOGLE_VERTEX_LOCATION");
}

/// Build default base URL
fn buildDefaultBaseUrl(allocator: std.mem.Allocator, project: []const u8, location: []const u8) ![]const u8 {
    return config_mod.buildBaseUrl(allocator, project, location, null);
}

/// The shared Google language model takes credentials through config fields that
/// https://github.com/smithersai/ai-zig/pull/12 adds. Its interface doesn't compile before that.
const google_config_has_credentials = @hasField(google_config.GoogleGenerativeAIConfig, "api_key");

/// Headers function for Google AI config.
/// Caller owns the returned HashMap and must call deinit() when done.
fn getHeadersFn(config: *const google_config.GoogleGenerativeAIConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
    if (comptime google_config_has_credentials) return buildHeaders(allocator, config.api_key, config.headers);
    return buildHeaders(allocator, null, null);
}

/// Headers function for Vertex config.
/// Caller owns the returned HashMap and must call deinit() when done.
fn getVertexHeadersFn(config: *const config_mod.GoogleVertexConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
    return buildHeaders(allocator, config.api_key, config.headers);
}

fn buildHeaders(
    allocator: std.mem.Allocator,
    api_key: ?[]const u8,
    extra: ?std.StringHashMap([]const u8),
) error{OutOfMemory}!std.StringHashMap([]const u8) {
    var headers = std.StringHashMap([]const u8).init(allocator);
    errdefer headers.deinit();

    if (api_key) |key| try headers.put("x-goog-api-key", key);
    try headers.put("Content-Type", "application/json");
    if (extra) |configured| try config_mod.mergeHeaders(&headers, configured);
    return headers;
}

/// Create a new Google Vertex AI provider with default settings
pub fn createVertex(allocator: std.mem.Allocator) GoogleVertexProvider {
    return GoogleVertexProvider.init(allocator, .{});
}

/// Create a new Google Vertex AI provider with custom settings
pub fn createVertexWithSettings(
    allocator: std.mem.Allocator,
    settings: GoogleVertexProviderSettings,
) GoogleVertexProvider {
    return GoogleVertexProvider.init(allocator, settings);
}

test "GoogleVertexProvider basic" {
    const allocator = std.testing.allocator;

    var provider = createVertex(allocator);
    defer provider.deinit();

    try std.testing.expectEqualStrings("google.vertex", provider.getProvider());
}

test "GoogleVertexProvider with custom settings" {
    const allocator = std.testing.allocator;

    var provider = createVertexWithSettings(allocator, .{
        .project = "my-project",
        .location = "us-central1",
    });
    defer provider.deinit();

    try std.testing.expectEqualStrings("google.vertex", provider.getProvider());
}

test "GoogleVertexProvider language model" {
    const allocator = std.testing.allocator;

    var provider = createVertex(allocator);
    defer provider.deinit();

    const model = provider.languageModel("gemini-2.0-flash");
    try std.testing.expectEqualStrings("gemini-2.0-flash", model.getModelId());
}

test "GoogleVertexProvider embedding model" {
    const allocator = std.testing.allocator;

    var provider = createVertex(allocator);
    defer provider.deinit();

    const model = provider.embeddingModel("text-embedding-004");
    try std.testing.expectEqualStrings("text-embedding-004", model.getModelId());
}

test "GoogleVertexProvider image model" {
    const allocator = std.testing.allocator;

    var provider = createVertex(allocator);
    defer provider.deinit();

    const model = provider.imageModel("imagen-3.0-generate-001");
    try std.testing.expectEqualStrings("imagen-3.0-generate-001", model.getModelId());
}

const getenv = @import("provider").getenv;

test "GoogleVertexProvider borrows a caller-provided base URL" {
    const url = "https://example.invalid";
    var provider = GoogleVertexProvider.init(std.testing.allocator, .{ .base_url = url });
    defer provider.deinit();
    try std.testing.expectEqualStrings(url, provider.base_url);
    try std.testing.expect(provider.owned_base_url == null);
}

test "GoogleVertexProvider borrows the express mode URL" {
    var provider = GoogleVertexProvider.init(std.testing.allocator, .{ .api_key = "test" });
    defer provider.deinit();
    try std.testing.expectEqualStrings(config_mod.express_mode_base_url, provider.base_url);
    try std.testing.expect(provider.owned_base_url == null);
}

test "models from the provider interface stay valid until deinit" {
    var provider = GoogleVertexProvider.init(std.testing.allocator, .{ .api_key = "dummy-key" });
    defer provider.deinit();

    // Calls the vtable functions directly because `asProvider` also needs the language model.
    var model_id = "text-embedding-004".*;
    const first = GoogleVertexProvider.embeddingModelVtable(&provider, &model_id).success;
    @memset(&model_id, 'x');
    const second = GoogleVertexProvider.embeddingModelVtable(&provider, "text-embedding-005").success;
    const images = GoogleVertexProvider.imageModelVtable(&provider, "imagen-3.0-generate-001").success;

    try std.testing.expectEqualStrings("text-embedding-004", first.getModelId());
    try std.testing.expectEqualStrings("text-embedding-005", second.getModelId());
    try std.testing.expectEqualStrings("google.vertex.embedding", first.getProvider());
    try std.testing.expectEqualStrings("imagen-3.0-generate-001", images.getModelId());
    try std.testing.expectEqualStrings("google.vertex.image", images.getProvider());
}
