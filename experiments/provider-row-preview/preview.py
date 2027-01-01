"""Offline V3 text-delta replay for one structured results envelope."""
import argparse
import gc
import json
import re
from statistics import median
from time import perf_counter_ns
import tracemalloc

HEADER = b'{"rows":['
HEADER_RE = re.compile(rb'[ \t\r\n]*\{[ \t\r\n]*"rows"[ \t\r\n]*:[ \t\r\n]*\[')
SPACE = b" \t\r\n"
# Only framing, not validation. String and non-string runs cannot overlap.
FLAT_ROW = re.compile(rb'\{[^"{}\[\]]*(?:"[^"\\]*(?:\\.[^"\\]*)*"[^"{}\[\]]*)*\}', re.S)
LIMIT = 8192
SAFE_INT = 2**53 - 1


class Reject(ValueError):
    pass


def unique(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise Reject("duplicate JSON key")
        obj[key] = val
    return obj


def decode(buf):
    try:
        return json.loads(buf.decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError) as exc:
        raise Reject("invalid UTF-8 or JSON") from exc


def row(obj):
    if type(obj) is not dict or obj.keys() != {"id", "label", "cents"}:
        raise Reject("expected a row with id, label and cents")
    ident, label, cents = obj["id"], obj["label"], obj["cents"]
    if (type(ident) is not int or not 0 <= ident <= SAFE_INT
            or type(cents) is not int or not -SAFE_INT <= cents <= SAFE_INT
            or type(label) is not str):
        raise Reject("invalid row field type or range")
    try:
        label.encode("utf-8")
    except UnicodeError as exc:
        raise Reject("unpaired surrogate") from exc
    return ident, label, cents


def document(buf):
    if not HEADER_RE.match(buf):
        raise Reject("expected the rows envelope")
    obj = decode(buf)
    if type(obj) is not dict or obj.keys() != {"rows"} or type(obj["rows"]) is not list:
        raise Reject("invalid rows envelope")
    return obj["rows"]


class FinishOnce:
    """Wire-compatible full-object baseline: decode only after successful EOF."""

    def __init__(self, emit):
        self.emit = emit
        self.raw = bytearray()

    def feed(self, delta):
        self.raw.extend(delta)

    def finish(self):
        for obj in document(self.raw):
            self.emit(row(obj))


class PrefixReplay(FinishOnce):
    """Proxy for the accumulated-prefix helper, not a run of Zig or a PR."""

    def __init__(self, emit):
        super().__init__(emit)
        self.previewed = False

    def feed(self, delta):
        super().feed(delta)
        # The pinned helper looks for the first '{' and last '}' each time.
        left, right = self.raw.find(b"{"), self.raw.rfind(b"}")
        if left < 0 or right <= left:
            return
        try:
            snapshot = document(self.raw[left:right + 1])
            if not self.previewed:
                values = [row(obj) for obj in snapshot]
                for value in values:
                    self.emit(value)
                self.previewed = True
        except Reject:
            pass

    def finish(self):
        # Enforce the same terminal envelope check as the finish-once lane.
        for obj in document(self.raw):
            value = row(obj)
            if not self.previewed:
                self.emit(value)


class RowFramer:
    """Single pass; retain at most one bounded record, not prior rows."""

    def __init__(self, emit):
        self.emit = emit
        self.pos = 0
        self.state = "header"
        self.buf = bytearray()
        self.quoted = self.escaped = False

    def feed(self, delta):
        i = 0
        size = len(delta)
        while i < size:
            byte = delta[i]
            i += 1
            state = self.state
            if state == "row":
                if len(self.buf) == LIMIT:
                    raise Reject("row exceeds byte cap")
                self.buf.append(byte)
                if self.escaped:
                    self.escaped = False
                elif self.quoted:
                    if byte == 92:
                        self.escaped = True
                    elif byte == 34:
                        self.quoted = False
                elif byte == 34:
                    self.quoted = True
                elif byte == 125:
                    value = row(decode(self.buf))
                    self.buf.clear()
                    self.state = "separator"
                    self.emit(value)
                elif byte in b"{[]":
                    raise Reject("row fields must be scalar")
                continue

            if state == "header":
                if self.pos not in (2, 3, 4, 5, 6) and byte in SPACE:
                    continue
                if byte != HEADER[self.pos]:
                    raise Reject("invalid envelope header")
                self.pos += 1
                if self.pos == len(HEADER):
                    self.state = "first"
                continue

            if byte in SPACE:
                continue
            if state in ("first", "next") and byte == 123:
                # Most rows fit in the current delta. Scan those in C via
                # the stdlib regex engine; retain state only for split rows.
                start = i - 1
                match = FLAT_ROW.match(delta, start, min(size, start + LIMIT))
                if match is None:
                    self.buf.append(byte)
                    self.state = "row"
                else:
                    self.emit(row(decode(match[0])))
                    self.state = "separator"
                    i = match.end()
            elif state in ("first", "separator") and byte == 93:
                self.state = "envelope_end"
            elif state == "separator" and byte == 44:
                self.state = "next"
            elif state == "envelope_end" and byte == 125:
                self.state = "tail"
            else:
                raise Reject("unexpected envelope byte")

    def finish(self):
        if self.state != "tail":
            raise Reject("incomplete envelope")


MODES = {"prefix-proxy": PrefixReplay, "finish-once": FinishOnce, "row-framer": RowFramer}


def replay(events, parser_type, notify):
    """The sink must treat all rows as previews until the terminal commit.

    Replay subset: one selected text block, successful finish, then transport
    completion. Events are local fixtures, not a V3 binding or network client.
    """
    phase, delta_n, ident = "new", 0, None
    parser = parser_type(lambda value: notify("preview", value, delta_n))
    try:
        for kind, value in events:
            if kind == "text_start" and phase == "new":
                phase, ident = "text", value
            elif kind == "text_delta" and phase == "text" and value[0] == ident:
                delta_n += 1
                parser.feed(value[1])
            elif kind == "text_end" and phase == "text" and value == ident:
                phase = "ended"
            elif kind == "finish" and phase == "ended" and value is True:
                phase = "finished"
            elif kind == "on_complete" and phase == "finished":
                phase = "done"
            elif kind == "on_error":
                raise Reject("transport error")
            else:
                raise Reject(f"unexpected event {kind} in {phase}")
        if phase != "done":
            raise Reject("stream did not complete")
        parser.finish()
    except Reject as exc:
        notify("abort", str(exc), delta_n)
    else:
        notify("commit", None, delta_n)


def events(chunks, success=True):
    yield "text_start", "report"
    for chunk in chunks:
        yield "text_delta", ("report", chunk)
    yield "text_end", "report"
    yield "finish", success
    yield "on_complete", None


def fixture(n):
    return json.dumps(
        {"rows": [{"id": i, "label": 'Line "item" \\ { [π🙂] }\n ' + str(i),
                   "cents": 87 * i - 102} for i in range(n)]},
        ensure_ascii=False, separators=(",", ":"),
    ).encode("utf-8")


def chunks(data, size):
    return (data[i:i + size] for i in range(0, len(data), size))


def measure(parser, data, size):
    first_ns = first_delta = count = total = end_delta = 0
    status = None
    start = perf_counter_ns()

    def sink(kind, value, delta_n):
        nonlocal first_ns, first_delta, count, total, status, end_delta
        if kind == "preview":
            if not count:
                first_ns, first_delta = perf_counter_ns() - start, delta_n
            count += 1
            total += value[0] + value[2] + len(value[1])
        else:
            status, end_delta = kind, delta_n

    replay(events(chunks(data, size)), parser, sink)
    return (perf_counter_ns() - start, first_ns, first_delta, count, total, status, end_delta)


def bench():
    print("case rows bytes chunk_bytes mode first_delta/all first_ms wall_ms peak_KiB")
    for case, n, size in (("report", 600, 256), ("one_byte", 85, 1), ("long", 8000, 2048)):
        data = fixture(n)
        expected = sum(v[0] + v[2] + len(v[1]) for v in map(row, document(data)))
        modes = list(MODES)
        results = {name: [] for name in modes}
        for rep in range(3):
            for name in modes[rep:] + modes[:rep]:
                m = measure(MODES[name], data, size)
                assert m[3:6] == (n, expected, "commit")
                results[name].append(m)
        for name in modes:
            samples = results[name]
            gc.collect()
            tracemalloc.start()
            measured = measure(MODES[name], data, size)
            peak = tracemalloc.get_traced_memory()[1]
            tracemalloc.stop()
            assert measured[3:6] == (n, expected, "commit")
            x = samples[0]
            print(f"{case} {n} {len(data)} {size} {name} {x[2]}/{x[6]} "
                  f"{median(m[1] for m in samples)/1e6:.3f} "
                  f"{median(m[0] for m in samples)/1e6:.3f} {peak/1024:.1f}")


def demo():
    for scenario, data, success in (
        ("complete", fixture(3), True),
        ("truncated", fixture(3)[:-3], True),
        ("non-successful finish", fixture(3), False),
    ):
        print(scenario)
        for name in ("finish-once", "row-framer"):
            def display(kind, value, delta_n):
                print(f"  {name:11} delta {delta_n:2}: {kind:7} {value!r}")
            replay(events(chunks(data, 13), success), MODES[name], display)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("task", choices=("demo", "bench"))
    {"demo": demo, "bench": bench}[cli.parse_args().task]()
