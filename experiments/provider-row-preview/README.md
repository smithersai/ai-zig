# Preview structured report rows without waiting for the last token

This standalone CPU reference consumes synthetic LanguageModelV3-style text
deltas. A developer can render a report row as provisional as soon as the
model closes that row, without retaining the full response in the adapter.
Actions, database writes and final UI state must wait for commit. Abort
revokes all provisional rows for that stream. The sink in the benchmark
does not retain rows; the application may choose to retain or page them.

## Reproduce

From the repository root, with Python 3 and no dependencies or network:

    cd experiments/provider-row-preview
    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v
    PYTHONDONTWRITEBYTECODE=1 python3 preview.py demo
    PYTHONDONTWRITEBYTECODE=1 python3 preview.py bench

The demo uses the same report bytes in two modes and shows truncation and
unsuccessful provider finish. The benchmark rotates lane order, reports
medians of three CPU wall-time runs, and measures tracemalloc peak separately.
All lanes receive identical payloads and byte cuts per case. first_delta is
deterministic and distinguishes earlier delivery from faster local parsing.
Memory excludes the prebuilt fixture and does not represent process RSS.

## Compared paths

* Main's streamObject returns an empty placeholder without starting a stream.
  Its disconnected helper accumulates each delta and looks for a parsable
  whole object. prefix-proxy replays that helper's first/last-brace search
  and whole-prefix parsing pattern over valid reports using Python, allowing
  an update once the envelope is complete. It also approximates the open
  PR #12 bridge's parse cadence, not its actual Zig performance or behavior
  on invalid documents. The proxy avoids re-emitting duplicate snapshots.
* finish-once is the proposed current-stack repair: wire the existing V3
  callbacks, buffer once, decode once on clean completion, emit rows then.
* row-framer is a projected stream: decode one row once, emit typed deltas,
  and validate the enclosing document and provider completion separately.
  It does not change the wire bytes or require a different provider ABI.
  Complete rows in one delta use a bounded framing scan; split rows keep
  lexical state across deltas. Both use the same JSON decoder and row check.

This is a deliberately narrow format: one text block with a literal "rows"
key and an array of flat objects containing id, label and cents. The two
integer fields must be safe JSON integers (id nonnegative); label is
Unicode. Duplicate keys, malformed JSON, extra fields and trailing data
fail. Row-framer caps the serialized row at 8 KiB; the whole-document
references do not enforce that cap. The cap trades generality for bounded
adapter memory. There is no generic JSON Schema, tool input, retry,
interleaved blocks, UI retention, live provider adapter or Zig ABI testing.
A future adapter must normalize finish reasons, own borrowed delta data
appropriately, and either publish previews for a new retry epoch or revoke
the old epoch before restarting. Don't use provisional rows as tool inputs.

Keep the streaming implementation experimental until a Zig integration
releases the first valid row before 10% of deltas in both representative
and adverse recorded provider replays (at least two distinct provider
adapters), never commits a failing replay, and uses <= 25% of the
finish-once adapter's peak allocation on long reports. Also require no
more than 20% regression in median end-to-end replay wall time versus
finish-once and equivalent committed rows for every supported valid
fixture. Keep the existing public API and the finish-once fallback.
