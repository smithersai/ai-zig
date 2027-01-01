# PORT-4158 — DeepInfra chat that survives a client reconnect

The user is a Zig SDK developer shipping a text-generation screen. A long generation
should become visible as it runs. If the screen reconnects, it should recover its
transcript and terminal status without resending the prompt or paying for another
generation. A provider disconnect is different: surface the partial text as failed,
never as a completed answer. This experiment does not resume provider inference.

## Three designs

- **Pinned main:** DeepInfra delegates to the OpenAI-compatible chat adapter.
  Its streaming method immediately reports UnsupportedStreaming. With an injected
  HTTP client, generate buffers the completion before returning. The benchmark
  runs offline behavior models of both paths, not the upstream Zig SDK.
- **Best same-stack improvement:** decode SSE into the existing Zig V3 callback,
  retaining finish, usage and errors. Give a healthy client immediate text and keep
  this as the default for callers that do not need reattachment. The direct arm
  models an SSE connection bound to one caller.
- **Different architecture:** one producer owns the generation; clients are
  replaceable subscribers to a per-run sequence of committed events. Consumers
  open a separate read connection after reconnect and replay ordered pages after
  their applied cursor. A reader can reconstruct the result even after the writer
  closes. Compare this SQLite/WAL prototype with direct SSE using the same text
  fixture and tokenizer-independent fake producer.

## Run (Python 3.10+ with standard SQLite; no network)

    cd experiments/PORT-4158
    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v
    PYTHONDONTWRITEBYTECODE=1 python3 replay.py demo
    PYTHONDONTWRITEBYTECODE=1 python3 replay.py bench --reps 7

The same logical generation supplies one JSON response to the buffered arm and
the same UTF-8 SSE trace to the streaming arms. The runner measures wall-clock
time on an absolute offered schedule (including deliberate pacing), not DeepInfra
latency. The fixture loop is serial: an over-budget commit can miss a deadline.
The current unsupported arm produces no text; a dash means no first-visible
latency exists. Detach cancels the caller-bound control, not the journal producer.
A cut while the client is away replays a failed result, never a success.
The burst run includes an unpaced 1,023-event backlog. SQLite byte counts include
the live database, WAL and shared memory. Correctness is exact synthetic text,
finish and token usage, or the precise delivered prefix plus explicit failure.

## Decision: EXPERIMENT, retain direct SSE as the first SDK improvement

Do not ship the broker as an SDK dependency yet. Pilot only if a permitted Zig/HTTP
integration with captured, shareable fixtures passes 100/100 randomized reattaches
with exact output and one upstream request each; 100/100 upstream cuts must stay
failures. On three target systems require journal p95 first-text overhead <=10 ms
versus direct SSE and p95 reattach <=50 ms for a 1,000-entry backlog with the same
durability. Measure the footprint at target concurrency and settle retention before
considering an opt-in release. A failed gate leaves the SDK on direct SSE.

This prototype is single-writer, single-run per file, local-machine, text-only, and
uses an in-process scripted detach schedule. It does not test real HTTP,
provider wire compatibility, Zig ABI, tools, multiple choices, process crashes,
provider restarts, slow-consumer concurrency or billing. Cursor plus rendered
state must be checkpointed together by a real app; no exactly-once side-effect
guarantee. Finish is committed only once the fixture sends [DONE]. No total journal
quota, eviction, producer crash recovery or deployment is implemented.
