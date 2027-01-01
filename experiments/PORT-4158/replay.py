"""Offline DeepInfra-shaped chat fixture: buffered, direct SSE, or journaled SSE."""
import argparse
from contextlib import closing, ExitStack
from dataclasses import dataclass, field
import json
from pathlib import Path
import sqlite3
import statistics
import tempfile
from time import perf_counter, sleep


class Protocol(ValueError):
    pass


class TextSSE:
    """Single-choice text only. Require finish_reason and [DONE] for success."""
    LIMIT = 64 * 1024

    def __init__(self):
        self.line = bytearray()
        self.data = []
        self.size = 0
        self.finish = self.usage = None
        self.done = False

    def feed(self, chunk):
        for i, part in enumerate(chunk.split(b"\n")):
            if i:
                yield from self.end_line(bytes(self.line).removesuffix(b"\r"))
                self.line.clear()
            if len(self.line) + len(part) > self.LIMIT:
                raise Protocol("line too long")
            self.line.extend(part)

    def end_line(self, line):
        if line.startswith(b"data:"):
            value = line[5:].removeprefix(b" ")
            self.size += len(value) + 1
            if self.size > self.LIMIT:
                raise Protocol("event too long")
            self.data.append(value)
        if line or not self.data:
            return
        raw = b"\n".join(self.data)
        self.data.clear()
        self.size = 0
        if self.done:
            raise Protocol("event after DONE")
        if raw == b"[DONE]":
            if self.finish is None:
                raise Protocol("DONE before finish")
            self.done = True
            return
        try:
            obj = json.loads(raw.decode("utf-8"))
            choices = obj["choices"]
            if not isinstance(choices, list):
                raise ValueError
            usage = obj.get("usage")
            if usage is not None:
                counts = [usage["prompt_tokens"], usage["completion_tokens"]]
                if any(type(n) is not int or n < 0 for n in counts):
                    raise ValueError
                self.usage = counts
            if not choices and usage is not None:
                return
            if len(choices) != 1 or self.finish is not None or choices[0]["index"] != 0:
                raise ValueError
            choice = choices[0]
            delta, finish = choice["delta"], choice.get("finish_reason")
            if any(v is not None and k not in ("content", "role") for k, v in delta.items()):
                raise ValueError
            text = delta.get("content")
            if text is not None and not isinstance(text, str):
                raise ValueError
            if finish is not None and finish not in ("stop", "length"):
                raise ValueError
        except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
            raise Protocol("invalid or unsupported text event") from None
        self.finish = finish
        if text:
            yield text


@dataclass
class View:
    cursor: int = 0
    pieces: list = field(default_factory=list)
    terminal: tuple | None = None
    first: float | None = None

    def apply(self, seq, kind, value):
        if seq != self.cursor + 1 or self.terminal is not None:
            raise ValueError("non-contiguous or post-terminal delivery")
        if kind == "text":
            if self.first is None:
                self.first = perf_counter()
            self.pieces.append(value)
        else:
            self.terminal = (kind, value)
        self.cursor = seq


def writer(path):
    db = sqlite3.connect(path, isolation_level=None)
    if db.execute("PRAGMA journal_mode=WAL").fetchone()[0] != "wal":
        db.close()
        raise RuntimeError("WAL not available")
    db.execute("PRAGMA synchronous=FULL")
    db.execute("CREATE TABLE events (seq INTEGER PRIMARY KEY, kind TEXT, payload TEXT)")
    return db


def follow(db, view, page=32):
    """Fetch bounded pages after the applied cursor; never infer success from EOF."""
    if page < 1:
        raise ValueError("invalid page size")
    start = view.cursor
    while True:
        rows = db.execute(
            "SELECT seq, kind, payload FROM events WHERE seq > ? ORDER BY seq LIMIT ?",
            (view.cursor, page),
        ).fetchall()
        for seq, kind, payload in rows:
            view.apply(seq, kind, json.loads(payload))
        if len(rows) < page:
            return view.cursor - start


@dataclass(frozen=True)
class Case:
    name: str
    count: int
    tick: float = 0
    detach: int | None = None
    attach: int | None = None
    cut: int | None = None
    fragment: int = 31

    def pieces(self):
        return [f"{i}: café • " for i in range(self.count)]

    def trace(self):
        def frame(obj):
            return b"data: " + json.dumps(obj, ensure_ascii=False).encode() + b"\r\n\r\n"

        for piece in self.pieces():
            yield frame({"choices": [{"index": 0, "delta": {"content": piece}}]})
        yield frame({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
        yield frame({"choices": [], "usage": {"prompt_tokens": 11,
                                               "completion_tokens": self.count}})
        yield b"data: [DONE]\r\n\r\n"

    def body(self):
        return json.dumps({"choices": [{"message": {"content": "".join(self.pieces())},
                                        "finish_reason": "stop"}],
                           "usage": {"prompt_tokens": 11, "completion_tokens": self.count}})


MODES = ("unsupported", "buffered", "direct", "journal")
CASES = (Case("steady", 64, .003),
         Case("reattach", 128, .002, detach=12, attach=96, fragment=1),
         Case("upstream-cut", 64, .002, cut=24, fragment=1),
         Case("cut-while-away", 128, .002, detach=12, attach=96, cut=48),
         Case("burst-reattach", 1024, detach=1, attach=1024))


def run(case, mode, path):
    view = View()
    parser = TextSSE()
    start = perf_counter()
    replay_ms = replayed = on_disk = 0
    requests = 0
    with ExitStack() as stack:
        db = stack.enter_context(closing(writer(path))) if mode == "journal" else None
        reader = None

        def attach():
            return sqlite3.connect(path, isolation_level=None)

        if db:
            reader = attach()
            stack.callback(lambda: reader.close() if reader is not None else None)

        def reattach():
            nonlocal reader, replayed, replay_ms
            t = perf_counter()
            reader = attach()
            replayed = follow(reader, view)
            replay_ms = 1000 * (perf_counter() - t)

        def emit(kind, value):
            if db is None:
                view.apply(view.cursor + 1, kind, value)
            else:
                db.execute("INSERT INTO events(kind,payload) VALUES (?,?)",
                           (kind, json.dumps(value)))
                if reader is not None:
                    follow(reader, view)

        if mode == "unsupported":
            emit("error", "UnsupportedStreaming")
        else:
            requests += 1  # One invocation of the fake producer, never an HTTP request.
            producer_start = perf_counter()

            def pace(index):
                # Offer against absolute deadlines, not a fresh delay after a commit.
                remaining = producer_start + case.tick * index - perf_counter()
                if remaining > 0:
                    sleep(remaining)

            try:
                for i, wire in enumerate(case.trace()):
                    pace(i)
                    if i == case.detach:
                        if not db:
                            raise Protocol("client_disconnected")
                        reader.close()
                        reader = None
                    if i == case.attach and db and reader is None:
                        reattach()
                    if i == case.cut:
                        raise Protocol("upstream_eof")
                    pace(i + 1)
                    if mode != "buffered":
                        for offset in range(0, len(wire), case.fragment):
                            for text in parser.feed(wire[offset:offset + case.fragment]):
                                emit("text", text)
                if mode == "buffered":
                    reply = json.loads(case.body())
                    choice = reply["choices"][0]
                    emit("text", choice["message"]["content"])
                    finish = [choice["finish_reason"], list(reply["usage"].values())]
                else:
                    if not parser.done:
                        raise Protocol("upstream_eof")
                    finish = [parser.finish, parser.usage]
                emit("done", finish)
            except Protocol as e:
                emit("error", str(e))
            if db and reader is None and case.attach is not None:
                # The terminal event is replayable even if it committed while absent.
                pace(case.attach)
                reattach()
        elapsed = 1000 * (perf_counter() - start)
        if db:
            on_disk = sum(p.stat().st_size for p in path.parent.glob(path.name + "*"))
    return view, (None if view.first is None else 1000 * (view.first - start),
                  elapsed, replay_ms, replayed, requests, on_disk)


def verify(case, mode, view, metrics):
    upto = case.count
    expected = ("done", ["stop", [11, case.count]])
    requests = 1
    if mode == "unsupported":
        expected, upto, requests = ("error", "UnsupportedStreaming"), 0, 0
    elif case.detach is not None and mode != "journal":
        expected = ("error", "client_disconnected")
        upto = 0 if mode == "buffered" else case.detach
    elif case.cut is not None:
        expected = ("error", "upstream_eof")
        upto = 0 if mode == "buffered" else case.cut
    assert view.terminal == expected, (case, mode, view.terminal, expected)
    assert "".join(view.pieces) == "".join(case.pieces()[:upto])
    assert metrics[4] == requests
    if mode == "journal" and case.attach is not None:
        should_replay = case.attach - case.detach
        if case.cut is not None and case.cut < case.attach:
            should_replay = case.cut - case.detach + 1  # Include the persisted error.
        assert metrics[3] == should_replay


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("action", choices=("demo", "bench"))
    ap.add_argument("--reps", type=int, default=7)
    ap.add_argument("--scratch", type=Path, help="parent directory for a fresh run directory")
    a = ap.parse_args()
    if a.reps < 1:
        ap.error("--reps must be positive")
    root = Path(tempfile.mkdtemp(prefix="port4158-", dir=a.scratch))
    if a.action == "demo":
        case = Case("demo", 8, detach=2, attach=7, fragment=1)
        for mode in MODES:
            v, m = run(case, mode, root / f"{mode}.db")
            verify(case, mode, v, m)
            print(f"{mode:>11} source_runs={m[4]} replayed={m[3]} "
                  f"terminal={v.terminal!r} text={''.join(v.pieces)!r}")
        return
    print("case/mode status first_ms(median) end_ms(median) "
          "reattach_ms(median,max) replayed source_runs sqlite_bytes(max)")
    for case in CASES:
        samples = {mode: [] for mode in MODES}
        for rep in range(a.reps):
            for mode in MODES[rep % 4:] + MODES[:rep % 4]:
                v, m = run(case, mode, root / f"{case.name}-{rep}-{mode}.db")
                verify(case, mode, v, m)
                samples[mode].append((v.terminal[0], *m))
        for mode, rows in samples.items():
            status, first, total, replay, replayed, runs, disk = zip(*rows)
            ttft = "-" if first[0] is None else f"{statistics.median(first):.3f}"
            print(f"{case.name}/{mode} {status[0]} {ttft} {statistics.median(total):.3f} "
                  f"{statistics.median(replay):.3f},{max(replay):.3f} "
                  f"{replayed[0]} {runs[0]} {max(disk)}")


if __name__ == "__main__":
    main()
