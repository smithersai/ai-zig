# PORT-4193: Perplexity answers you can check

An experiment beside `packages/perplexity`. Nothing in the SDK is changed.

## The job

People use Perplexity instead of another model to get a current answer *and see
what it rests on*. A developer using the Zig package cannot pass that on today.
The shipped provider returns one block of text, drops the sources, has no
streaming, and ignores `PerplexityProviderSettings.api_key` and `headers`.

It also speaks only `/chat/completions`. The documentation in
`@ai-sdk/perplexity` 5.0.55 (npm, 2026-12-23) says Perplexity supports Sonar
Chat Completions "only until September 27, 2026" and moves language requests to
`/v1/agent`. Perplexity's own SDK 0.47.0 still contains both calls. Whether the
old endpoint still answers was not tested here: no live call was made.

## The designs

| | what the reader gets |
|---|---|
| `original` | the shipped package, unchanged |
| `stack` | best version of today's shape: Agent API, live text, numbered sources as V3 `source` parts (`src/agent.zig`) |
| `evidence` | each sentence is bound to the passage it cites; the reader sees that passage, or a warning, as soon as the sentence is complete (`src/evidence.zig`) |
| `overlap` | ablation: `evidence` with only word overlap |

The evidence ledger is deterministic, runs locally and calls no model. It checks
numbers (with units and rounding), names, direction words, negation and word
coverage against the source text the API returned. It never says a claim is
true or false, only whether the returned source text backs it.

## Run it

Needs Zig 0.17.1 and Python 3. Only 127.0.0.1 is contacted.

    cd experiments/PORT-4193
    zig build test
    zig build -Doptimize=ReleaseSafe
    python3 lab.py zig-out/bin/pplx-lab          # all measurements
    python3 lab.py zig-out/bin/pplx-lab demo h2  # rendered answer

## Results

All facts, answers and errors are synthetic and were written by the same author
as the checker. The holdout set was frozen before the checker was written and
not scored until the checker was finished; the checker was not changed after
that. The author still knew its contents, so this is not independent evidence.

| holdout: 24 wrong and 25 correct cited claims | wrong claims flagged | correct claims flagged |
|---|---|---|
| `original` | 0 | 0 |
| `stack` (a marker with no such source) | 1 (4%) | 0 |
| `overlap` | 9 (38%) | 3 (12%) |
| `evidence` | 19 (79%, 95% CI 60-91%) | 4 (16%, 95% CI 6-35%) |

- With unrelated sources, or sources without text, 0 of 79 claims are marked
  supported.
- Verdicts are identical for every chunk size, for CRLF, for lost deltas and for
  sources that arrive last. A cut, failed or malformed stream is an error.
- With simulated pacing (300 ms search, 15 ms per word, 7 runs, one machine) the
  first text appears after 318 ms instead of 1187 ms, because the shipped
  package waits for the whole answer. Verdicts follow the end of their sentence
  by 15 ms, which is the one word of look-ahead that shows the sentence is over.
- Checking costs about 55 us per sentence with 20 sources of 3 KB, and preparing
  those sources costs about 1 ms each.

What it misses: swapped roles ("A bought B" for "B bought A"), a contrast inside
one passage ("faster on scans but slower on lookups"), two figures next to each
other. What it flags wrongly: paraphrase with few shared words ("sole
shareholder" for "owns 100% of the shares").

## Decision: EXPERIMENT

One wrong warning per six correct claims teaches readers to ignore warnings, so
the evidence design is not ready to replace anything. The `stack` part is worth
adopting by itself.

SWITCH if, on at least 300 cited claims from real Agent API answers, labelled by
two people who did not write the checker, it

1. flags at least 70% of the claims the returned source text does not back,
2. flags at most 5% of the claims it does back,
3. costs no more than 5 ms of checking per sentence, and
4. at least 80% of cited sources come with usable text.

STAY with `stack` if 2 or 4 fails after one revision. The endpoint question is
settled by one authenticated request to each path.

## Limits

- Wire shapes come from the type definitions and source of the two npm packages
  above, not from captured traffic. The marker spelling (`[1]`, `[web:1]`) in
  Agent API text is an assumption.
- `StdHttpClient` offers gzip but passes compressed stream bytes on unread. If a
  server compresses the event stream, both new designs report an incomplete
  stream. That needs a fix in `provider-utils`.
- `ai.streamText` drops `source` parts, so SDK users must read them from the
  model interface.
- Tools, images and structured output are refused, not ignored.
- English only. Pacing in the latency table is simulated.
