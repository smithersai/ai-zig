// ElevenLabs Provider for Zig AI SDK
//
// This module currently provides provider configuration, request headers, and
// speech and transcription model identifiers. Speech synthesis, voice cloning,
// and transcription requests are not implemented yet, so
// `ElevenLabsProviderSettings.http_client` is currently unused.

pub const provider = @import("elevenlabs-provider.zig");
pub const ElevenLabsProvider = provider.ElevenLabsProvider;
pub const ElevenLabsProviderSettings = provider.ElevenLabsProviderSettings;
pub const ElevenLabsSpeechModel = provider.ElevenLabsSpeechModel;
pub const ElevenLabsTranscriptionModel = provider.ElevenLabsTranscriptionModel;
pub const createElevenLabs = provider.createElevenLabs;
pub const createElevenLabsWithSettings = provider.createElevenLabsWithSettings;

test {
    @import("std").testing.refAllDecls(@This());
}
