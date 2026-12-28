const std = @import("std");
const provider_utils = @import("provider-utils");
const provider_v3 = @import("provider").provider;

const config_mod = @import("deepseek-config.zig");
const chat_model = @import("deepseek-chat-language-model.zig");

/// DeepSeek Provider settings
pub const DeepSeekProviderSettings = struct {
    /// Base URL for API calls
    base_url: ?[]const u8 = null,

    /// API key
    api_key: ?[]const u8 = null,

    /// Custom headers
    headers: ?std.StringHashMap([]const u8) = null,

    /// HTTP client
    http_client: ?provider_utils.HttpClient = null,
};

/// DeepSeek Provider
pub const DeepSeekProvider = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    settings: DeepSeekProviderSettings,
    base_url: []const u8,

    owned_models: provider_utils.OwnedModels = .{},

    pub const specification_version = "v3";

    /// Create a new DeepSeek provider
    pub fn init(allocator: std.mem.Allocator, settings: DeepSeekProviderSettings) Self {
        const base_url = settings.base_url orelse "https://api.deepseek.com";

        return .{
            .allocator = allocator,
            .settings = settings,
            .base_url = base_url,
        };
    }

    /// Deinitialize the provider
    pub fn deinit(self: *Self) void {
        self.owned_models.deinit();
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        _ = self;
        return "deepseek";
    }

    /// Create a language model
    pub fn languageModel(self: *Self, model_id: []const u8) chat_model.DeepSeekChatLanguageModel {
        return chat_model.DeepSeekChatLanguageModel.init(
            self.allocator,
            model_id,
            self.buildConfig("deepseek.chat"),
        );
    }

    /// Create a language model (alias)
    pub fn chat(self: *Self, model_id: []const u8) chat_model.DeepSeekChatLanguageModel {
        return self.languageModel(model_id);
    }

    /// Build config for models
    fn buildConfig(self: *Self, provider_name: []const u8) config_mod.DeepSeekConfig {
        return .{
            .provider = provider_name,
            .base_url = self.base_url,
            .headers_fn = getHeadersFn,
            .api_key = self.settings.api_key,
            .headers = self.settings.headers,
            .http_client = self.settings.http_client,
        };
    }

    /// Generic model handles stay valid until provider deinit. Model IDs remain borrowed.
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
        const model = self.owned_models.add(self.allocator, self.languageModel(model_id)) catch |err| return .{ .failure = err };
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

fn getApiKeyFromEnv() ?[]const u8 {
    return getenv("DEEPSEEK_API_KEY");
}

/// Caller owns the returned HashMap and must call deinit() when done.
fn getHeadersFn(config: *const config_mod.DeepSeekConfig, allocator: std.mem.Allocator) error{OutOfMemory}!std.StringHashMap([]const u8) {
    var headers = std.StringHashMap([]const u8).init(allocator);
    errdefer headers.deinit();

    try headers.put("Content-Type", "application/json");

    if (config.api_key orelse getApiKeyFromEnv()) |api_key| {
        const auth_header = try std.fmt.allocPrint(
            allocator,
            "Bearer {s}",
            .{api_key},
        );
        try headers.put("Authorization", auth_header);
    }

    if (config.headers) |extra| try provider_utils.mergeHeaders(&headers, extra);
    return headers;
}

pub fn createDeepSeek(allocator: std.mem.Allocator) DeepSeekProvider {
    return DeepSeekProvider.init(allocator, .{});
}

pub fn createDeepSeekWithSettings(
    allocator: std.mem.Allocator,
    settings: DeepSeekProviderSettings,
) DeepSeekProvider {
    return DeepSeekProvider.init(allocator, settings);
}

test "DeepSeekProvider basic" {
    const allocator = std.testing.allocator;

    var provider = createDeepSeekWithSettings(allocator, .{});
    defer provider.deinit();

    try std.testing.expectEqualStrings("deepseek", provider.getProvider());
}

test "DeepSeekProvider language model" {
    const allocator = std.testing.allocator;

    var provider = createDeepSeekWithSettings(allocator, .{});
    defer provider.deinit();

    const model = provider.languageModel("deepseek-chat");
    try std.testing.expectEqualStrings("deepseek-chat", model.getModelId());
}

const getenv = @import("provider").getenv;

test "DeepSeek retains distinct V3 language handles until provider deinit" {
    var provider = DeepSeekProvider.init(std.testing.allocator, .{ .base_url = "https://example.invalid" });
    defer provider.deinit();
    const api = provider.asProvider();
    const first = api.languageModel("first").success;
    const second = api.languageModel("second").success;
    try std.testing.expect(first.impl != second.impl);
    try std.testing.expectEqualStrings("first", first.getModelId());
    try std.testing.expectEqualStrings("second", second.getModelId());
}

test "DeepSeek reports unsupported streaming without finish or completion" {
    const Probe = struct {
        const Self = @This();
        events: usize = 0,
        failure: ?anyerror = null,

        fn part(ptr: ?*anyopaque, _: @import("provider").LanguageModelV3StreamPart) void {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            self.events += 1;
        }

        fn fail(ptr: ?*anyopaque, err: anyerror) void {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            self.failure = err;
        }

        fn complete(ptr: ?*anyopaque, _: ?@import("provider").LanguageModelV3.StreamCompleteInfo) void {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            self.events += 1;
        }
    };
    var provider = DeepSeekProvider.init(std.testing.allocator, .{ .base_url = "https://example.invalid" });
    defer provider.deinit();
    const model = provider.asProvider().languageModel("chat").success;
    var probe = Probe{};
    model.doStream(.{ .prompt = &.{} }, std.testing.allocator, .{
        .on_part = Probe.part,
        .on_error = Probe.fail,
        .on_complete = Probe.complete,
        .ctx = &probe,
    });
    try std.testing.expectEqual(error.UnsupportedStreaming, probe.failure.?);
    try std.testing.expectEqual(0, probe.events);
}
