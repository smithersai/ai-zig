// Hume AI Provider for Zig AI SDK
//
// This module provides building blocks for Hume AI API integration:
// - Provider configuration and request headers
// - Speech request body construction
// - Expression model metadata
//
// It does not send requests: `http_client` is currently unused, and
// `asProvider().speechModel()` returns `error.NoSuchModel`.

pub const provider = @import("hume-provider.zig");
pub const HumeProvider = provider.HumeProvider;
pub const HumeProviderSettings = provider.HumeProviderSettings;
pub const HumeSpeechModel = provider.HumeSpeechModel;
pub const HumeExpressionModel = provider.HumeExpressionModel;
pub const SpeechOptions = provider.SpeechOptions;
pub const Prosody = provider.Prosody;
pub const createHume = provider.createHume;
pub const createHumeWithSettings = provider.createHumeWithSettings;

test {
    @import("std").testing.refAllDecls(@This());
}
