// Black Forest Labs Provider for Zig AI SDK
//
// This module provides request-building helpers for the Black Forest Labs API:
// - FLUX image model IDs (Pro, Dev, Schnell, Kontext)
// - JSON request bodies and request headers
//
// Image generation is not implemented yet: nothing here sends requests, polls for
// results or reads `http_client`, and `asProvider().imageModel(...)` returns
// `error.NoSuchModel` for every model ID.

pub const provider = @import("black-forest-labs-provider.zig");
pub const BlackForestLabsProvider = provider.BlackForestLabsProvider;
pub const BlackForestLabsProviderSettings = provider.BlackForestLabsProviderSettings;
pub const BlackForestLabsImageModel = provider.BlackForestLabsImageModel;
pub const ImageModels = provider.ImageModels;
pub const ImageGenerationOptions = provider.ImageGenerationOptions;
pub const createBlackForestLabs = provider.createBlackForestLabs;
pub const createBlackForestLabsWithSettings = provider.createBlackForestLabsWithSettings;

test {
    @import("std").testing.refAllDecls(@This());
}
