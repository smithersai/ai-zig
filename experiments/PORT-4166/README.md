# PORT-4166: interruptible speech for a Zig voice agent

A developer should be able to speak committed text before the reply is complete
and replace an interrupted turn without stale audio and without reconnecting the
multiplexed transport. Test the hard part (delivery to a bounded PCM renderer) in
isolation before choosing a provider integration.

- **Today:** at 56f26eba1f0913202f454e6f5f634a938e9248db, ElevenLabs speech is a
  model descriptor; the provider's speech vtable returns NoSuchModel. The SDK
  streamSpeech finishes without chunks. The stub row is a source-derived model,
  not a compiled Zig run.
- **Repair on current stack:** implement SpeechModelV3 buffered generation; for
  low latency compare pooled binary HTTP streaming per committed clause, draining
  clauses in order. Calls may overlap, but start emitting as soon as the current
  clause's bytes arrive. The production control should also pass previous_text
  when supported, so the continuity comparison is not against isolated text. This is the HTTP reference, not today's adapter.
- **Different architecture:** one duplex transport with provider contexts per
  turn. Each committed clause is sent with flush; a locally cancelled turn is
  invalidated and its PCM removed immediately, independently of a remote close.
  New turns do not wait for old final messages. Both streams get the same
  playback gate; safety and low latency are not effects of WebSocket alone.

Run from the repository root with Python 3. No dependencies, sockets, devices,
real speech or credentials are used.

    python3 experiments/PORT-4166/slice.py test
    python3 experiments/PORT-4166/slice.py demo
    python3 experiments/PORT-4166/slice.py bench

The fixture replays the same committed fragments into each transport and checks
exact synthetic PCM bytes. Transport timing is scripted (80 ms startup, with a
60 ms WS continuation penalty for the jitter control); the paced benchmark
actually waits for the fixture clock. Neither is service latency. Downstream
body/message bytes omit headers and framing and include late delivery. PCM peak
counts bytes staged for playout, not total memory or server backlog. HTTP uses
odd reads; WebSocket parses bounded base64 JSON messages with context checks.
On queue overload the turn fails explicitly; it does not silently drop samples,
pretend ElevenLabs has a credit API, or restart already spoken text.

The provider mock treats context close as end-of-output after queued audio. Live
behavior, retries, socket lifetimes, mixed HTTP/WS failover, audio alignment,
voice continuity, provider format support, device cancellation and cost have
not been verified. Before shipping, test flush/close semantics and PCM format,
use an actual audio device and bound its queue, and continue to support the
buffered entry point. Do not set production defaults based on these results.

**Decision: EXPERIMENT.** Repair HTTP independently. Consider duplex promotion
only if on paired progressive replies (at least 100 per network condition) it
reduces p95 stalled playback time at least 30% versus warmed rolling HTTP,
p95 time to first audible frame is no more than 30 ms worse, and 1,000 randomized
interrupts render zero old frames beyond one 20 ms hardware buffer with no
silent PCM loss. A continuity claim also needs a blinded listening test.

Public wire references (descriptions only):
- https://elevenlabs.io/docs/api-reference/text-to-speech/stream
- https://elevenlabs.io/docs/api-reference/text-to-speech/v-1-text-to-speech-voice-id-multi-stream-input
