# PORT-4197: buy each Replicate image exactly once

**Decision: EXPERIMENT.** Do not switch yet. The ledger design wins on a loopback mock, but it depends on two behaviours of the real prediction list that nobody has measured.

## The job

A Zig developer wants to turn prompts into image files, pay for each image once, and lose none when the network drops or the process dies.

`packages/replicate` cannot make an image today. `asProvider().imageModel(id)` always returns `NoSuchModel`, and no code sends a request. Its 25 unit tests pass.

Porting the usual client would fix that but leave a costly gap. Replicate charges when it accepts a prediction, and we found no idempotency key in its official clients. If the response is lost, the caller must either risk buying twice or give up an image it may have paid for.

## The designs

| Mode | Design |
| --- | --- |
| `original` | The package as it is |
| `cautious` | Best fix on the current stack: a blocking `ImageModelV3` behind `ai.generateImage`, using `Prefer: wait`, 32 threads, timeouts and atomic files. It never retries a create that may have been accepted |
| `retry` | The same, but it does retry those creates |
| `ledger` | A purchase ledger. It writes the intent to disk before each create, then uses the account's prediction list to find purchases whose response never arrived. One list request also reports progress for many jobs |

All modes share one HTTP transport, so no design wins through its transport.

## Results

One run on a shared 4-core Linux machine, `-Doptimize=safe`, 60 ms response delay, 0.3 to 1.2 s per prediction. "Extra" counts charges beyond one per image, after rerunning until every image exists.

| Scenario | `cautious` extra, time | `retry` extra, time | `ledger` extra, time |
| --- | --- | --- | --- |
| 48 images, no faults | 0, 2.20 s | 0, 2.19 s | 0, **2.66 s** |
| 1 in 5 create responses lost | 11, 4.29 s | 11, 2.27 s | 0, 2.65 s |
| 1 in 8 create responses never sent | 6, 8.83 s | 6, 8.85 s | 0, 3.23 s |
| 429, 500, 503 and cut downloads | 9, 6.34 s | 9, 8.55 s | 0, 7.23 s |
| Killed once, at 10 different times (480 images) | not run | 277 | 0 |
| Killed every 0.4 s, 8 times, plus lost responses | 316, 7.57 s | 307, 5.78 s | 0, 3.03 s |
| 400 images, 64 in flight | 0, 6.46 s | 0, 6.49 s | 0, **8.39 s** |

`original` delivered 0 images in each of the first four scenarios.

The ledger is slower when nothing goes wrong. Over seven rounds of 32 images the median was 1.72 s against 1.34 s for `retry`, or 1.51 s with `feed_ms=100`. Peak memory for 400 images was 19 MB against 59 MB.

The stall row favours the ledger partly because `Prefer: wait` needs a longer timeout (6.5 s against 1.5 s here).

## Controls

- 12 identical jobs get 12 different predictions.
- Other predictions in the same account are not taken, including older identical ones.
- A failed prediction, an expired file and a reused key with different input are reported and not bought again.
- When the list lags longer than the settle window (4 s against 1.5 s), the ledger **does** buy extra: 26 charges for 20 images. This is its real limit.

## Not measured

No live call was made. These need a real account:

- how soon a new prediction appears in `GET /v1/predictions`;
- whether the list returns `input` unchanged, large or file inputs included. The official JavaScript types say it has `input`;
- rate limits, TLS and real run times.

By design, the ledger can also adopt another client's prediction if it has the same model and input and was created at about the same time as a create whose response was lost. Power loss was not tested; only `SIGKILL` was.

## What would change the decision

Make 500 creates on a live account, with the owner's approval, and cut 10% of the connections after sending. Kill the process 20 times along the way.

- **SWITCH** if there are 0 extra charges and 0 missing images, every prediction is listed with matching input within 10 s, and the median batch takes at most 1.10 times as long as `retry`.
- **STAY** on the current stack, and ship the `cautious` design, if any prediction is missing from the list after 10 s or comes back with different input.

## Run it

Needs Zig 0.17.1, Node 22.2 or later and Python 3. Nothing leaves the machine.

```sh
cd experiments/PORT-4197
zig build install test -Doptimize=safe
python3 bench.py                                    # everything, about 4 minutes
python3 bench.py zig-out/bin/port4197 lost          # shortest demo
```
