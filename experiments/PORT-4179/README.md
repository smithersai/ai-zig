# Live voice turns for Hume (experiment, PORT-4179)

A voice agent should start speaking while the language model is still writing,
stop the instant it is interrupted, and then know which words the person heard,
so the next model call does not assume they heard the rest.

`packages/hume` cannot produce audio today: its speech model returns
`NoSuchModel`, and `streamSpeech` reports success with zero bytes.

- `src/ledger.zig` records what reached the speaker. `interrupt` silences output
  and returns the exact prefix of the text that was heard. If timestamps are
  missing or do not match, it returns a lower bound with `exact = false`.
- `src/pacer.zig` commits text at sentence ends, and mid-sentence only when
  buffered speech runs low.
- `src/hume.zig` has two transports: one HTTP request per commit, and one duplex
  WebSocket that resumes after a drop.

## Run

From this directory, with Zig 0.17.1 and Python 3.13:

    zig build test
    zig build -Doptimize=ReleaseSafe
    pip install --target /tmp/pylib websockets
    mkdir -p /tmp/results
    PYTHONPATH=/tmp/pylib python3 bench/run.py --bench zig-out/bin/bench --out /tmp/results --only "today;typical;interrupt" --trials 1

Drop `--only` for every scenario (about 18 minutes; playback is real time).
Add `--latency-ms 500 --speedup 1.3` for a slow voice model, and `--cert`/`--key`
with a self-signed `localhost` certificate to include TLS. Each run leaves the
samples that were played as 48 kHz mono 16-bit PCM.

## Results

Loopback mock, synthetic tones, emulated network. Median ms from the first
language-model token to the first audio; 5 runs each (3 for the last two rows).

| Scenario | whole reply | per sentence | paced HTTP | duplex |
|---|---|---|---|---|
| 40 ms round trip, 30 ms/token | 2100 | 840 | 330 | 330 |
| 150 ms round trip | 2420 | 1270 | 440 | 440 |
| 250 ms/token | 13980 | 4360 | 990 | 990 |
| 250 ms/token, 150 ms round trip | 14260 | 4700 | 1100 | 1100 |
| voice model 500 ms, 1.3x real time | 2460 | 1250 | 730 | 730, 600 ms of gaps |
| same, 250 ms/token | 14360 | 4750 | 1390, 130 ms of gaps | 1390, 1040 ms of gaps |

- Interruption: the reported text matched the words decoded from the played
  samples in 20 of 20 runs. Keeping all generated text overstated by 23-53 words.
- Pacing and the ledger give the gains. Duplex does not beat paced HTTP on first
  audio and is worse with a slow voice model.
- A socket dropped mid-turn lost no words in 4 of 4 runs. One run, dropped during
  the first word, repeated that torn word. The HTTP transport has no retry yet.

## What the mock assumes

It synthesizes serially per socket but in parallel across HTTP requests, which
causes duplex's gaps and its lower discarded audio. Whether Hume does the same
is unknown. Also unverified against the live service: timestamps relative to the
snippet, 48 kHz PCM, and how short mid-sentence commits sound.
