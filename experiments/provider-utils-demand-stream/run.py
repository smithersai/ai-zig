"""Run python3 -B run.py {test,demo,bench,all}. Synthetic inputs only."""
from concurrent.futures import ThreadPoolExecutor
from json import JSONDecodeError, dumps, loads
from math import ceil
from statistics import median
from sys import argv
from time import perf_counter_ns

from stream import Pull, Replay, StreamLimit, push


def framed(delta, finish=None):
    obj = {"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
    return b"data: " + dumps(obj, ensure_ascii=False).encode() + b"\n\n"


def tool(arguments, name=None):
    function = {"arguments": arguments}
    fields = {"index": 0, "function": function}
    if name:
        function["name"] = name
        fields.update(id="call_local", type="function")
    return {"tool_calls": [fields]}


DONE = b"data: [DONE]\n\n"
TICK = framed({"content": "x"})
TURN = (framed({"content": "Draft \u2603 "}) + framed({"content": "ready."})
        + framed(tool('{"page":', "open_page")) + framed(tool("2}"))
        + framed({}, "tool_calls") + DONE)
EXPECTED = ("Draft \u2603 ready.", "open_page", {"page": 2}, "tool_calls")


class Transcript:
    def __init__(self, on_text=lambda: None, stop=False):
        self.parts, self.args = [], []
        self.finish = self.name = None
        self.calls = self.errors = 0
        self.on_text, self.stop = on_text, stop

    def receive(self, data):
        self.calls += 1
        try:
            choice = loads(data)["choices"][0]
        except (JSONDecodeError, UnicodeDecodeError):
            self.errors += 1
            return True
        delta = choice["delta"]
        if "content" in delta:
            if not self.parts:
                self.on_text()
            self.parts.append(delta["content"])
        for call in delta.get("tool_calls", []):
            assert call["index"] == 0
            fun = call["function"]
            self.name = fun.get("name", self.name)
            self.args.append(fun["arguments"])
        self.finish = choice["finish_reason"] or self.finish
        return not (self.stop and self.parts)

    def result(self):
        return ("".join(self.parts), self.name, loads("".join(self.args)), self.finish)


def run(mode, source, consume, quantum=8192, limit=65536):
    if mode != "pull":
        return push(source, consume, legacy=mode == "today", limit=limit)
    cursor = Pull(source, quantum, limit)
    try:
        while True:
            state, event = cursor.poll()
            if state == "end" or (state == "event" and consume(event) is False):
                return
            assert state != "wait", "finite replay was not ready"
    finally:
        cursor.close()


def test():
    aligned = Transcript()
    run("today", Replay(TURN), aligned.receive)
    assert aligned.result() == EXPECTED and not aligned.errors

    legacy = Transcript()
    run("today", Replay(TURN, 7), legacy.receive)
    assert legacy.errors > 0 and legacy.finish is None and not legacy.parts

    splits = (1, 2, 3, 7, 17, 63, 128, 257, 8192)
    for mode in ("push+", "pull"):
        for nl in (b"\n", b"\r\n", b"\r"):
            wire = b"\xef\xbb\xbf: note" + nl + TURN.replace(b"\n", nl)
            for stride in splits:
                t = Transcript()
                run(mode, Replay(wire, stride), t.receive, quantum=11)
                assert t.result() == EXPECTED and not t.errors, (mode, nl, stride)
        events = []
        run(mode, Replay(b": ignored\r\ndata:\r\ndata: {}\r\n\r\n"
                         b"data: \n\n"
                         b"data: [DONE]\r\rdata: no-blank\n", 1), events.append)
        assert events == [b"\n{}", b""], events
        t = Transcript()
        run(mode, Replay(b"data: invalid\n\n" + TURN, 5), t.receive)
        assert t.errors == 1 and t.result() == EXPECTED
        for wire in (b"data: " + b" " * 500,
                     b"data: 1234567890\n" * 20 + b"\n"):
            src = Replay(wire, 7)
            prior = []
            try:
                run(mode, src, prior.append, limit=64)
            except StreamLimit:
                assert not prior and src.closed and src.pos < len(wire)
            else:
                raise AssertionError("missing record bound")

    src = Replay(b":" + b"x" * 100 + b"\n" + TICK)
    cursor = Pull(src, quantum=1)
    for i in range(102):
        assert cursor.poll() == ("yield", None)
        assert src.pos == i + 1
    state = "yield"
    while state == "yield":
        state, event = cursor.poll()
    assert state == "event" and event == TICK[6:-2]
    src.ready = False
    assert cursor.poll() == ("wait", None)
    reads = src.reads
    cursor.close()
    assert cursor.poll() == ("end", None) and src.reads == reads

    bad = Transcript()
    run("pull", Replay(TURN[:TURN.index(framed({}, "tool_calls"))] +
                       framed({}, "tool_calls")[:-1]), bad.receive)
    assert bad.finish is None
    print("test: aligned and fragmented negative controls; 54 replay cases;"
          " framing, malformed JSON, limits, wait/cancel, incomplete finish PASS")


def demo():
    first, other = Replay(TURN, 7), Replay(TURN, 7)
    first.ready = False
    a, b = Pull(first), Pull(other)
    assert a.poll() == ("wait", None)
    before = first.reads
    t = Transcript()
    while not b.closed:
        state, event = b.poll()
        if state == "event":
            t.receive(event)
    idle_reads = first.reads - before
    assert not idle_reads and t.result() == EXPECTED
    first.ready = True
    state, event = a.poll()
    assert state == "event" and event == framed({"content": "Draft \u2603 "})[6:-2]
    a.close()
    print("demo:", t.result(), "| paused lane: additional reads while peer finished:",
          idle_reads, "| resume delivered its first event")


def panel(mode, sizes, workers=1):
    sources = [Replay(TICK * n + DONE, len(TICK) * 32) for n in sizes]
    times = [0] * len(sizes)
    decode = []
    for i in range(len(sizes)):
        def mark(i=i):
            times[i] = perf_counter_ns() - start
        decode.append(Transcript(mark))
    start = perf_counter_ns()
    if mode == "pull":
        jobs = [(i, Pull(src)) for i, src in enumerate(sources)]
        while jobs:
            next_jobs = []
            for i, job in jobs:
                state, event = job.poll()
                if state == "event":
                    decode[i].receive(event)
                assert state != "wait", "finite panel replay was not ready"
                if state != "end":
                    next_jobs.append((i, job))
            jobs = next_jobs
    elif workers == 1:
        for i, src in enumerate(sources):
            run(mode, src, decode[i].receive)
    else:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            fs = [pool.submit(run, mode, src, decode[i].receive)
                  for i, src in enumerate(sources)]
            for f in fs:
                f.result()
    total = perf_counter_ns() - start
    assert all(times)
    assert all(not t.errors and t.parts == ["x"] * n for t, n in zip(decode, sizes))
    return sorted(times)[ceil(.95 * len(times)) - 1] / 1e6, total / 1e6


def bench():
    modes = [("today", 1), ("push+", 1), ("pull", 1)]
    scenarios = [("single", [8192]), ("small", [256] * 4 + [6] * 12),
                 ("skewed", [8192] * 4 + [6] * 12)]
    for label, sizes in scenarios:
        rows = modes + ([("push+", 4)] if len(sizes) > 1 else [])
        calls = {row: [] for row in rows}
        for i in range(7):
            k = i % len(rows)
            for mode, workers in rows[k:] + rows[:k]:
                calls[(mode, workers)].append(panel(mode, sizes, workers))
        for (mode, workers), results in calls.items():
            first, total = map(median, zip(*results))
            print(f"{label} {mode}/{workers}: p95-first {first:.3f} ms;"
                  f" completes {total:.3f} ms (median of 7)")
    body = TICK * 8192 + DONE
    for mode in ("today", "push+", "pull"):
        src = Replay(body, len(TICK) * 32)
        t = Transcript(stop=True)
        run(mode, src, t.receive)
        assert src.pos == (len(body) if mode == "today" else len(TICK) * 32)
        assert t.calls == (8192 if mode == "today" else 1)
        print(f"stop {mode}: body bytes read {src.pos}/{len(body)};"
              f" decoded events {t.calls}")


if __name__ == "__main__":
    mode, = argv[1:]
    assert mode in ("test", "demo", "bench", "all")
    for name in ("test", "demo", "bench"):
        if mode in (name, "all"):
            globals()[name]()
