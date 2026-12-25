# PORT-4202: live captions you can leave and rejoin

Pinned against smithersai/ai-zig main
56f26eba1f0913202f454e6f5f634a938e9248db. No production changes.
REQUIRES: Python 3.10+ with standard-library SQLite. No downloads at runtime.

    cd experiments/PORT-4202
    python3 -m unittest -v exercise
    python3 exercise.py demo
    python3 exercise.py bench

To ingest your own local synthetic fixture and replay only rows after cue 1:

    python3 -c 'from exercise import CONNECTED, frame; import sys; sys.stdout.buffer.write(CONNECTED+frame(0)+frame(1))' | python3 exercise.py record captions.db
    python3 exercise.py resume captions.db 1

Use a fresh database name on every recording. Input is newline-delimited JSON
with one decoded Rev Streaming message per line, not microphone audio and not
WebSocket frames. The documented response types are connected/partial/final:
https://docs.rev.ai/api/streaming/responses. Do not point these commands at a
service. Demo/bench use authored fixtures, not actual recognition output.

A draft replaces the single transient display cue. A final is committed before
being displayed; after a viewer disconnects, fetch pages only after its last
stored cue number. A fresh viewer needs the whole transcript. If the recorder
terminates, open the journal read-only and keep the committed prefix without
claiming completion or persisting a guess. A trusted adapter would mark complete
only after a verified drain; input EOF alone is not sufficient. This slice
assumes one stream and writer, no provider replay, and serial ingest/replay.
A cursor belongs to one database and the client must retain its matching prefix.
No microphone transport, auth, reconnect of upstream audio, real-time ASR,
word-level export, sustained load, or production rollout is included.

The benchmark uses the same persisted final cues for complete archive refetch
and cursor replay, with a 128-row page size. Wire bytes are UTF-8 JSONL
payloads, excluding network overhead. Timing is local query/encode/decode/apply,
51 interleaved trials after warmup per case. Checkpoint construction and fixture
generation are excluded. Ingest reports wall and process CPU time separately.
The same fixtures also feed an untimed single-result reference. It returns
nothing before drain, then returns the same finals. Neither the reference nor
full refetch benchmarks the released SDK or measures remote service latency
or recognition accuracy.
