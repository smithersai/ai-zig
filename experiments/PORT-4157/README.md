# PORT-4157: live, loss-aware transcription for `packages/deepgram`

**Decision: EXPERIMENT.** Keep the package's API and HTTP path, and trial this
live session beside them. Do not switch production code on this evidence: the
recognizer here is a local stand-in, so Deepgram's real accuracy, speed and
billing are unmeasured.

## The user and the unmet job

`packages/deepgram` is one of this repository's own provider modules, built and
tested by the root `build.zig`. Its user is a Zig developer adding speech to an
app. Their most consequential job is showing people what is being said while they
say it, without losing words when the network fails.

Today the package cannot transcribe at all. `transcriptionModel()` returns a
struct with a query-string builder and no request method, and the `ProviderV3`
entry point returns `error.NoSuchModel`. The query builder also leaves values
unencoded: `keywords = "R&D budget:2"` becomes `keywords=R&D budget:2`
(`bench.zig` has a test showing this).

## What was compared

| Design | How it works |
| --- | --- |
| original | The shipped provider through its public interface |
| batch | Shipped query builder and `StdHttpClient`, one POST after speech ends |
| rolling-N | Best improvement on the current stack: POST the unconfirmed audio every N ms and keep words that have settled |
| live | `live.zig`: one WebSocket, audio kept until its words are final, automatic recovery |
| naive-live | Ablation: the same socket without replay |

`live.zig` never makes `sendAudio` wait for the network. After a dropped or
silent connection it redials, transcribes the backlog with one ordinary POST,
then streams on from the last final word. Timestamps stay on the caller's clock,
each final word is delivered once, and unrecoverable audio is reported as a `gap`
with `complete = false`.

## Results

Three 21-second scripts (129 words) per cell, played at real-time speed. Latency
is from the end of a spoken word to its first correct appearance. Each cell is
the worst of the three scripts. "Audio sent" is the audio uploaded divided by the
audio spoken, which is the cost if the service bills by audio duration.

| Condition | Design | Words lost or wrong | Captions p50 / p95 | Audio sent |
| --- | --- | --- | --- | --- |
| Good network, 80 ms round trip | original | 129 | none | 0.00x |
| Good network, 80 ms round trip | batch | 0 | 10.82 / 19.96 s | 1.00x |
| Good network, 80 ms round trip | rolling-4000 | 0 | 2.42 / 3.97 s | 1.16x |
| Good network, 80 ms round trip | rolling-1000 | 0 | 0.66 / 1.06 s | 1.56x |
| Good network, 80 ms round trip | rolling-250 | 0 | 0.22 / 0.34 s | 3.34x |
| Good network, 80 ms round trip | live | 0 | 0.30 / 0.44 s | 1.00x |
| 300 ms round trip | rolling-4000 | 0 | 2.63 / 4.19 s | 1.16x |
| 300 ms round trip | rolling-1000 | 0 | 0.89 / 1.28 s | 1.56x |
| 300 ms round trip | rolling-250 | 0 | 0.62 / 0.72 s | 2.54x |
| 300 ms round trip | live | 0 | 0.55 / 0.67 s | 1.00x |
| One dropped connection | rolling-4000 | 0 | 2.42 / 3.98 s | 1.16x |
| One dropped connection | rolling-1000 | 0 | 0.70 / 1.11 s | 1.59x |
| One dropped connection | rolling-250 | 0 | 0.25 / 0.34 s | 3.33x |
| One dropped connection | live | 0 | 0.32 / 0.92 s | 1.25x |
| One dropped connection | naive-live | 15 | 0.30 / 0.44 s | 0.99x |
| Four drops | rolling-4000 | 0 | 2.42 / 3.98 s | 1.16x |
| Four drops | rolling-1000 | 0 | 0.72 / 1.73 s | 1.70x |
| Four drops | rolling-250 | 0 | 0.24 / 0.34 s | 3.38x |
| Four drops | live | 0 | 0.58 / 0.96 s | 1.63x |
| Four drops | naive-live | 33 | 0.32 / 0.44 s | 0.95x |
| 3 s outage | rolling-4000 | 0 | 2.99 / 7.40 s | 1.11x |
| 3 s outage | rolling-1000 | 0 | 0.82 / 4.15 s | 1.53x |
| 3 s outage | rolling-250 | 0 | 0.26 / 2.62 s | 2.97x |
| 3 s outage | live | 0 | 0.36 / 2.76 s | 1.25x |
| 3 s outage | naive-live | 34 | 0.30 / 0.44 s | 0.84x |
| Connection goes silent | rolling-4000 | 0 | 2.42 / 3.98 s | 1.16x |
| Connection goes silent | rolling-1000 | 0 | 0.84 / 5.16 s | 1.49x |
| Connection goes silent | rolling-250 | 0 | 0.30 / 4.39 s | 2.74x |
| Connection goes silent | live | 0 | 0.34 / 2.68 s | 1.24x |
| Connection goes silent | naive-live | 33 | 0.30 / 0.44 s | 0.86x |

- Against today's package: from no transcript to captions about 0.3 s after each word.
- Against rolling POSTs that send a similar amount of audio (`rolling-4000`,
  1.16x), captions appear about 8 times sooner at the median.
- **Against `rolling-250`, live is not faster.** On a good network rolling-250 is
  about 0.1 s quicker and it also loses no words. It uploads 3.3 times the audio
  in 84 requests instead of 1. At 300 ms round trip live is slightly quicker.
- With repeated drops live captions slow to about 0.6 s at the median and up
  to 1.6x audio sent; rolling-250 stays near 0.24 s.
- Words are marked final sooner by rolling-250 (0.65 s against 1.7 s), because the
  live service waits for a pause.
- If the service emits interim results once per second of audio instead of every
  250 ms, live captions take 0.66 s (median) and 1.1 s (p95).

Controls that must fail, and do: a wrong key, a dead server, and a 2-second
buffer facing a 5-second outage all return `complete = false`. The naive socket
loses or garbles 15 to 34 of 129 words in every connection-loss scenario, so the
harness can see loss. In the silent-connection rows, part of live's lead comes from
its shorter timeout (3 s against 5 s).

A caller who mutes for 12 seconds keeps the connection and loses nothing. The slowest
`sendAudio` call in any of these runs took 4.3 ms, on a machine shared with other jobs.

## Limits

- `mock_deepgram.py` decodes tones, not speech. It follows the message shapes in
  Deepgram's public Python SDK 7.24.0; its delays (40 ms each way, 100 ms per
  result) are assumptions. No live service was called.
- Rolling POSTs give a recognizer about a second of context. Any accuracy cost of
  that is not modelled.
- Rolling is credited with free connection setup. `StdHttpClient` really opens a
  new connection for every request.
- The 1.25x cap on replay speed, and close code 1008 being permanent, come from
  memory of Deepgram's guidance and need checking.
- TLS works and recovers against a local certificate. A server-initiated TLS key
  update has not been exercised. `std.crypto.tls.Client` shares state between
  reads and writes, so `live.zig` serialises them; Zig's thread
  sanitizer reports no races with that in place.
- Pausing audio in the middle of a word for over a second splits that word.
- Mono linear16 only. No diarization, multichannel audio, proxy support or
  `ProviderV3` integration.

## Threshold

Move to SWITCH only if, on at least 60 minutes of real speech through the real
service, live shows **all** of:

1. median caption latency of 0.5 s or less, and p95 of 1.0 s or less;
2. billed audio at most half that of the slowest rolling interval whose median
   caption latency is within 0.2 s of live;
3. word error rate no worse than the single batch POST by more than 1 point;
4. no lost or repeated words, beyond batch's own errors, across 100 forced
   disconnects.

Go back to STAY, and ship rolling POSTs instead, if 2 or 4 fails.

## Run it

Needs Zig 0.17.1, Python 3 and, for `--tls`, openssl. From the repository root:

```sh
sh experiments/PORT-4157/build.sh /tmp/port4157                             # unit tests, then the binary
python3 experiments/PORT-4157/runs.py /tmp/port4157/bench /tmp/port4157/r   # all scenarios, about 11 minutes
python3 experiments/PORT-4157/runs.py /tmp/port4157/bench /tmp/port4157/r --only drop-x4 --tls
```

To watch captions survive a drop and a two-second outage (the audio file is
written by the previous commands):

```sh
python3 experiments/PORT-4157/mock_deepgram.py --port 8080 --fault drop@3.1 --fault outage@6+2 &
curl -s --noproxy '*' http://localhost:8080/__start
/tmp/port4157/bench --base http://localhost:8080 --audio /tmp/port4157/r/speech-1.raw --human
```
