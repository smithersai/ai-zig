"""Fixtures, CPU/wall benchmark, tests and a runnable offline caption client."""
import argparse
import json
from pathlib import Path
from statistics import median
import sys
from tempfile import TemporaryDirectory
from time import perf_counter_ns, process_time_ns, sleep
import unittest

from captions import FRAME, Journal, Replica, encode, hypothesis

CONNECTED = encode({"type": "connected"})


def words(i):
    return f"Platform {i + 1}: café service is boarding."


def frame(i, kind="final", text=None):
    start = i * 2.0
    if text is None:
        text = words(i)
    parts = [(word, "text") for word in text.split(" ")]
    elements = []
    for value, element_type in parts:
        if elements:
            elements.append({"type": "punct", "value": " "})
        elements.append({"type": element_type, "value": value})
    return encode({"type": kind, "ts": start, "end_ts": start + 1.5,
                   "elements": elements})


def expected(n):
    return [(i + 1, i * 2.0, i * 2.0 + 1.5, words(i)) for i in range(n)]


class BatchReference:
    """Ideal completed-job contract, not a transport or a provider implementation."""
    def __init__(self):
        self._cues = []

    def feed(self, raw):
        kind, cue = hypothesis(raw)
        if kind == "final":
            self._cues.append((len(self._cues) + 1, *cue))

    def result(self, *, drained):
        return self._cues if drained else None


def catch_up(journal, display):
    size = 0
    for page in journal.pages(display.cursor):
        size += len(page)
        display.apply_page(page)
    return size


class Correctness(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name, "cues.db")

    def test_revision_and_final(self):
        with Journal(self.path, create=True) as j:
            j.accept(CONNECTED)
            j.accept(frame(0, "partial", "Platform ate"))
            self.assertEqual(j.draft[2], "Platform ate")
            j.accept(frame(0, "partial", "Platform eight"))
            self.assertEqual(j.draft[2], "Platform eight")
            self.assertEqual(list(j.pages(0)), [])
            j.accept(frame(0))
            self.assertIsNone(j.draft)
            j.finish(drained=True)
        with Journal(self.path) as j:
            self.assertEqual(j.state, "complete")
            d = Replica()
            catch_up(j, d)
            self.assertEqual(d.rows, expected(1))

    def test_interrupt_discards_draft_and_replays_committed_prefix(self):
        with Journal(self.path, create=True) as j:
            j.accept(CONNECTED)
            for i in range(140):
                j.accept(frame(i))
            j.accept(frame(140, "partial", "unconfirmed"))
        with Journal(self.path) as j:
            self.assertEqual(j.state, "incomplete")
            self.assertIsNone(j.draft)
            d = Replica(expected(5))
            pages = list(j.pages(d.cursor))
            self.assertEqual(len(pages), 2)
            for p in pages:
                d.apply_page(p)
                d.apply_page(p)
            self.assertEqual(d.rows, expected(140))
            self.assertEqual(catch_up(j, d), 0)
            for bad in (-1, 141, True):
                with self.assertRaises(ValueError):
                    list(j.pages(bad))

    def test_one_result_control_matches_finals_but_not_live_draft(self):
        batch = BatchReference()
        with Journal(self.path, create=True) as j:
            for raw in (CONNECTED, frame(0, "partial", "Platform won"),
                        frame(0), frame(1, "partial", "Platform too"), frame(1)):
                batch.feed(raw)
                j.accept(raw)
                self.assertIsNone(batch.result(drained=False))
                if hypothesis(raw)[0] == "partial":
                    self.assertIsNotNone(j.draft)
            self.assertEqual(j.state, "open")
            j.finish(drained=True)
            d = Replica()
            catch_up(j, d)
            self.assertEqual(d.rows, batch.result(drained=True))
            self.assertEqual(d.rows, expected(2))

    def test_gap_and_conflict_do_not_mutate_replica(self):
        rows = expected(3)
        d = Replica(rows[:1])
        for bad in (rows[1:2] + [(4, *rows[2][1:])], [(1, 0, 1.5, "wrong")]):
            with self.assertRaises(ValueError):
                d.apply_page(encode(bad))
            self.assertEqual(d.rows, rows[:1])
        d.apply_page(encode(rows))
        self.assertEqual(d.rows, rows)

    def test_invalid_wire_and_ordering(self):
        with Journal(self.path, create=True) as j:
            with self.assertRaises(ValueError):
                j.finish(drained=True)
            with self.assertRaises(ValueError):
                j.accept(frame(0))
            j.accept(CONNECTED)
            for bad in (CONNECTED, b"{", b"[]" + b" " * FRAME, b"null",
                        b'{"type":"final","ts":0,"end_ts":1}',
                        b'{"type":"final","ts":2,"end_ts":1,"elements":[]}',
                        b'{"type":"partial","ts":NaN,"end_ts":1,"elements":[]}'):
                with self.assertRaises(ValueError):
                    j.accept(bad)
            self.assertEqual(list(j.pages(0)), [])
            j.finish(drained=False)
            self.assertEqual(j.state, "incomplete")
            with self.assertRaises(ValueError):
                j.accept(frame(0))


def percentile95(samples):
    return sorted(samples)[(95 * len(samples) + 99) // 100 - 1] / 1e6


def benchmark(path, n, partials, cursor, repeats=51):
    truth = expected(n)
    payloads = [(tuple(frame(i, "partial", f"Platform {i} / revision {k}")
                       for k in range(partials)), frame(i)) for i in range(n)]
    with Journal(path, create=True) as j:
        j.accept(CONNECTED)
        elapsed, cpu = perf_counter_ns(), process_time_ns()
        first = None
        for draft_frames, final_frame in payloads:
            for draft in draft_frames:
                j.accept(draft)
                if first is None:
                    first = perf_counter_ns() - elapsed
            j.accept(final_frame)
        j.finish(drained=True)
        ingest_wall = (perf_counter_ns() - elapsed) / 1e6
        ingest_cpu = (process_time_ns() - cpu) / 1e6

    # Evaluate the one-result contract on the identical fixture, outside timing.
    batch = BatchReference()
    batch.feed(CONNECTED)
    for drafts, final in payloads:
        for draft in drafts:
            batch.feed(draft)
        batch.feed(final)
        assert batch.result(drained=False) is None
    assert batch.result(drained=True) == truth

    # Fresh read connection. Compare a client with a checkpoint to one refetching
    # the complete archive. Same corpus, storage, page size, encoder and client.
    with Journal(path) as j:
        durations = {"full": [], "resume": []}
        sizes = {}
        for i in range(repeats + 1):  # One discarded warmup per design.
            for policy in (("full", "resume") if i % 2 == 0 else ("resume", "full")):
                d = Replica(truth[:cursor] if policy == "resume" else ())
                start = perf_counter_ns()
                size = catch_up(j, d)
                took = perf_counter_ns() - start
                assert d.rows == truth and j.state == "complete"
                if i:
                    durations[policy].append(took)
                    sizes[policy] = size
        assert catch_up(j, Replica(truth)) == 0
        # Negative control: stream without replay has no missed final cues.
        assert Replica(truth[:cursor]).rows != truth
        # Zero-cache control: "resume" from zero must send the complete archive.
        assert catch_up(j, Replica()) == sizes["full"]
    print(json.dumps({
        "cues": n, "partial_frames": n * partials, "cursor": cursor,
        "no_replay_missing": n - cursor, "zero_cache_bytes": sizes["full"],
        "first_draft_adapter_us": round(first / 1e3, 1),
        "ingest_wall_ms": round(ingest_wall, 2), "ingest_cpu_ms": round(ingest_cpu, 2),
        "batch_pre_drain_results": 0, "batch_final_cues": len(batch.result(drained=True)),
        "trials": repeats, "payload_bytes": sizes,
        "p50_ms": {k: round(median(v) / 1e6, 4) for k, v in durations.items()},
        "p95_ms": {k: round(percentile95(v), 4) for k, v in durations.items()},
    }, sort_keys=True))


def demo():
    with TemporaryDirectory() as scratch:
        path = Path(scratch, "demo.db")
        with Journal(path, create=True) as j:
            j.accept(CONNECTED)
            connected_at = perf_counter_ns()
            j.accept(frame(0, "partial", "Platform won"))
            print("DRAFT", j.draft[2], f"({(perf_counter_ns()-connected_at)/1e6:.3f} ms in adapter)")
            sleep(0.05)  # Visible fixture pacing only, not a service latency.
            j.accept(frame(0, "partial", "Platform one"))
            print("DRAFT (replaces)", j.draft[2])
            sleep(0.05)
            j.accept(frame(0))
            d = Replica()
            catch_up(j, d)
            print("FINAL", d.rows[-1])
            j.accept(frame(1))  # Reader is disconnected.
            j.finish(drained=True)
        with Journal(path) as j:
            size = catch_up(j, d)
            print("RESUMED", d.rows[-1], f"({size} bytes; cursor={d.cursor})")
            print("BATCH (visible only after end)", " ".join(row[3] for row in d.rows))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    cmds = p.add_subparsers(dest="command", required=True)
    for cmd in ("demo", "bench"):
        cmds.add_parser(cmd)
    cmds.add_parser("record").add_argument("db", type=Path)
    read = cmds.add_parser("resume")
    read.add_argument("db", type=Path)
    read.add_argument("cursor", type=int)
    args = p.parse_args()
    if args.command == "demo":
        demo()
    elif args.command == "bench":
        print("python", sys.version.split()[0])
        with TemporaryDirectory() as scratch:
            benchmark(Path(scratch, "typical.db"), 120, 3, 114)
            benchmark(Path(scratch, "adverse.db"), 3600, 8, 3540)
    elif args.command == "record":
        with Journal(args.db, create=True) as j:
            while line := sys.stdin.buffer.readline(FRAME + 2):
                if not line.endswith(b"\n"):
                    raise ValueError("oversize or unterminated JSONL frame")
                row = j.accept(line)
                if row is not None:
                    print("FINAL", row, flush=True)
                elif j.draft is not None:
                    print("DRAFT", j.draft, flush=True)
            j.finish(drained=False)  # Input EOF is not verified provider EOS.
    else:
        with Journal(args.db) as j:
            for page in j.pages(args.cursor):
                sys.stdout.buffer.write(page)
            print(j.state, file=sys.stderr)


if __name__ == "__main__":
    main()
