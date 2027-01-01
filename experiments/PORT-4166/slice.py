"""Offline adapter/renderer replay: bytes are fixture PCM, not generated speech."""
import argparse
import base64
import heapq
import json
import statistics
import struct
import time

FRAME, STEP, CAP = 640, 20, 6 * 640    # 16 kHz, signed 16-bit mono, 20 ms
WIRE_LIMIT = 16_384
TEXT = ("The library is open.", "Walk past the desk.", "Turn left at the stairs.",
        "Let's start again.", "Take the lift.")
ROUTES = ("stub", "batch", "http", "duplex")
NORMAL = [(20, 1, 0, False), (180, 1, 1, False), (340, 1, 2, True)]
CASES = {
    "normal": NORMAL,
    "jitter": [(20, 1, 0, False), (280, 1, 1, False), (540, 1, 2, True)],
    "interrupt": [(20, 1, 0, False), (140, 1, 1, False),
                  (160, 2, 3, False), (320, 2, 4, True)],
    "burst": NORMAL,
}


def pcm(text):
    i = TEXT.index(text)
    return b"".join(struct.pack("<h", 100 * (i + 1) + j) * (FRAME // 2)
                    for j in range(8))


class Sink:
    """Ordered PCM staging; the device receives at most one quantum per tick."""
    def __init__(self, cap=CAP):
        self.cap = cap
        self.out = []
        self.peak = self.gaps = self.late = 0
        self.begin("none")

    def begin(self, turn):
        self.turn, self.lanes = turn, {}
        self.lane, self.end, self.queued = 0, None, 0
        self.error, self.started, self.complete = None, False, False

    def fail(self, why):
        self.error = why
        self.lanes.clear()
        self.queued = 0

    def push(self, turn, lane, data, done):
        if turn != self.turn:
            self.late += 1
            return
        if self.error or self.complete:
            return
        if lane < self.lane or (self.end is not None and lane > self.end):
            self.fail("unexpected lane")
            return
        q, final = self.lanes.get(lane, (bytearray(), False))
        if final or (done and (len(q) + len(data)) % 2):
            self.fail("invalid PCM end")
        elif self.queued + len(data) > self.cap:
            self.fail("PCM queue full")
        else:
            q.extend(data)
            self.lanes[lane] = (q, done)
            self.queued += len(data)
            self.peak = max(self.peak, self.queued)

    def skip_drained(self):
        while self.lane in self.lanes:
            q, final = self.lanes[self.lane]
            if q or not final:
                break
            del self.lanes[self.lane]
            self.lane += 1
        self.complete = self.end is not None and self.lane > self.end

    def tick(self, now):
        if self.error:
            return
        self.skip_drained()
        if self.complete:
            return
        q, final = self.lanes.get(self.lane, (b"", False))
        if len(q) >= FRAME or (q and final):
            n = min(FRAME, len(q))
            self.out.append((now, self.turn, bytes(q[:n])))
            del q[:n]
            self.queued -= n
            self.started = True
            self.skip_drained()
        elif self.started:
            self.gaps += STEP


def field(obj, a, b, default=None):
    if a in obj and b in obj and obj[a] != obj[b]:
        raise ValueError("inconsistent aliases")
    return obj.get(a, obj.get(b, default))


def receive_ws(sink, message):
    try:
        if len(message) > WIRE_LIMIT:
            raise ValueError("message size")
        obj = json.loads(message)
        if not isinstance(obj, dict):
            raise ValueError("object required")
        turn = field(obj, "context_id", "contextId")
        if not isinstance(turn, str) or not turn:
            raise ValueError("missing context")
        if turn != sink.turn:
            sink.late += 1
            return
        done = field(obj, "is_final", "isFinal", False)
        audio = obj.get("audio")
        if type(done) is not bool or (audio is None and not done):
            raise ValueError("missing audio or final")
        if audio is not None and not isinstance(audio, str):
            raise ValueError("invalid audio field")
        data = b"" if audio is None else base64.b64decode(audio, validate=True)
        sink.push(turn, 0, data, done)
    except (ValueError, RecursionError):
        sink.fail("invalid WS message")


class FixtureWire:
    """Scripted HTTP body/WS message source, no sockets or synthesis."""
    def __init__(self, sink, scenario):
        self.sink, self.scenario = sink, scenario
        self.events, self.requests, self.commands = [], [], []
        self.tail, self.order, self.body_bytes = {}, 0, 0

    def at(self, when, fn, *args):
        self.order += 1
        heapq.heappush(self.events, (when, self.order, fn, args))

    def pump(self, now):
        while self.events and self.events[0][0] <= now:
            _, _, fn, args = heapq.heappop(self.events)
            fn(*args)

    def emit(self, when, turn, lane, data, done, ws):
        if ws:
            msg = {"context_id": turn, "is_final": done}
            if data:
                msg["audio"] = base64.b64encode(data).decode("ascii")
            wire = json.dumps(msg, separators=(",", ":"))
            self.body_bytes += len(wire)
            self.at(when, receive_ws, self.sink, wire)
        else:
            self.body_bytes += len(data)
            self.at(when, self.sink.push, turn, lane, data, done)

    def stream(self, now, turn, lane, data, ws):
        delay = 80 + (60 if ws and self.scenario == "jitter" and turn in self.tail else 0)
        first = max(now + delay, self.tail.get(turn, 0)) if ws else now + delay
        size = len(data) if self.scenario == "burst" else 2 * FRAME
        for pos in range(0, len(data), size):
            packet = data[pos:pos+size]
            when = first + (pos // size) * 2 * STEP
            # HTTP byte reads need not end at an audio sample boundary.
            parts = (packet,) if ws or size > 2 * FRAME else (packet[:641], packet[641:])
            for piece in parts:
                self.emit(when, turn, lane, piece, False, ws)
        end = first + ((len(data) - 1) // size) * 2 * STEP + STEP
        if ws:
            self.tail[turn] = end + STEP
        else:
            self.emit(end, turn, lane, b"", True, False)

    def post(self, now, turn, lane, text, buffered):
        self.requests.append((turn, text))
        data = b"".join(map(pcm, text.splitlines()))
        if buffered:
            self.emit(now + 80 + len(data) // FRAME * STEP, turn, lane, data, True, False)
        else:
            self.stream(now, turn, lane, data, False)

    def send(self, now, message):
        cmd = json.loads(message)
        self.commands.append(cmd)
        turn = cmd["context_id"]
        if cmd.get("flush"):
            self.stream(now, turn, 0, pcm(cmd["text"].strip()), True)
        elif cmd.get("close_context"):
            # Deliberately keeps in-flight packets. Local cancellation cannot rely on ACK.
            self.emit(max(now, self.tail.get(turn, now)), turn, 0, b"", True, True)
        else:
            assert cmd["text"] == " "


def replay(route, scenario, paced=False):
    sink = Sink(64 * FRAME if route == "batch" else CAP)
    wire = FixtureWire(sink, scenario)
    parts, closed = [], False
    inputs = iter(CASES[scenario])
    event = next(inputs, None)
    first_wall = None
    start = time.perf_counter()
    for now in range(0, 1801, STEP):
        if paced:
            time.sleep(max(0, start + now / 1000 - time.perf_counter()))
        if event and now == event[0]:
            _, ordinal, piece, final = event
            text, turn = TEXT[piece], str(ordinal)

            def send(**fields):
                wire.send(now, json.dumps(fields))

            if sink.turn != turn:
                if route == "duplex" and parts and not closed:
                    send(context_id=sink.turn, close_context=True)
                parts, closed = [], False
                sink.begin(turn)
                if route == "duplex":
                    send(context_id=turn, text=" ")
            parts.append(text)
            if route == "http":
                if final:
                    sink.end = len(parts) - 1
                wire.post(now, turn, len(parts) - 1, text, False)
            elif route == "batch" and final:
                sink.end = 0
                wire.post(now, turn, 0, "\n".join(parts), True)
            elif route == "duplex":
                send(context_id=turn, text=text + " ", flush=True)
                if final:
                    sink.end = 0
                    send(context_id=turn, close_context=True)
                    closed = True
            event = next(inputs, None)
        wire.pump(now)
        sink.tick(now)
        if paced and sink.out and first_wall is None:
            first_wall = round((time.perf_counter() - start) * 1000, 2)
    return sink, wire, first_wall


def check():
    assert not replay("stub", "normal")[0].out
    for scenario in ("normal", "jitter", "interrupt"):
        turn = str(CASES[scenario][-1][1])
        gold = b"".join(pcm(TEXT[i]) for _, t, i, _ in CASES[scenario] if str(t) == turn)
        for route in ROUTES[1:]:
            s, _, _ = replay(route, scenario)
            assert s.complete and not s.error, (route, scenario, s.error, len(s.out))
            assert b"".join(x for _, t, x in s.out if t == turn) == gold
            if scenario == "interrupt":
                assert all(t == "2" for ms, t, _ in s.out if ms >= 160)
                if route != "batch":
                    assert s.late > 0 and any(t == "1" for _, t, _ in s.out)
    a, _, _ = replay("http", "normal")
    b, w, _ = replay("duplex", "normal")
    assert a.out == b.out and a.gaps == b.gaps == 0
    assert len(w.commands) == 5 and not w.requests
    _, w, _ = replay("duplex", "interrupt")
    assert [c["context_id"] for c in w.commands if c.get("close_context")] == ["1", "2"]
    assert replay("duplex", "jitter")[0].gaps > replay("http", "jitter")[0].gaps
    for route in ("http", "duplex"):
        s, _, _ = replay(route, "burst")
        assert s.error == "PCM queue full" and s.peak <= CAP and not s.out
    s = Sink()
    s.begin("2")
    s.end = 1
    s.push("2", 1, pcm(TEXT[1])[:FRAME], True)    # later HTTP lane ready first
    s.tick(0)
    assert not s.out
    s.push("2", 0, pcm(TEXT[0])[:641], False)
    s.push("2", 0, pcm(TEXT[0])[641:642], True)   # sample-aligned partial tail
    for tick in (20, 40, 60):
        s.tick(tick)
    assert s.complete and [x for _, _, x in s.out] == [
        pcm(TEXT[0])[:FRAME], pcm(TEXT[0])[FRAME:642], pcm(TEXT[1])[:FRAME]]
    s.begin("2")
    receive_ws(s, '{"contextId":"1","audio":"!"}')
    assert not s.error and s.queued == 0 and s.late == 1
    s.end = 0
    receive_ws(s, '{"contextId":"2","audio":"AAA="}')
    receive_ws(s, '{"contextId":"2","isFinal":true}')
    s.tick(80)
    assert s.complete and s.out[-1] == (80, "2", b"\x00\x00")
    for bad in ('{"context_id":"2","audio":"!"}', '{"context_id":"2","audio":"AA==","is_final":true}',
                '{"context_id":"2","contextId":"1","is_final":true}', " " * (WIRE_LIMIT + 1)):
        s.begin("2")
        receive_ws(s, bad)
        assert s.error and s.queued == 0
    print("PASS: byte-exact playback, lane order, turn replacement, equal timing control, "
          "slow WS control, partial frames, wire errors, and bounded overload")


def demo():
    print("scenario route first_ms replacement_ms gaps_ms lost_stale peak_pcm_B body_B frames status")
    for scenario in CASES:
        for route in ROUTES:
            s, w, _ = replay(route, scenario)
            old = next((ms for ms, t, _ in s.out if t == "1"), "-")
            new = next((ms - 160 for ms, t, _ in s.out if t == "2"), "-")
            print(scenario, route, old, new, s.gaps, s.late, s.peak, w.body_bytes,
                  len(s.out), s.error or ("drained" if s.complete else "no output"))


def bench():
    for route in ROUTES[1:]:
        runs = []
        for _ in range(101):
            start = time.perf_counter_ns()
            replay(route, "normal")
            runs.append((time.perf_counter_ns() - start) / 1000)
        _, _, wall = replay(route, "normal", paced=True)
        print(f"{route}: replay CPU-loop wall p50={statistics.median(runs):.1f}us "
              f"p95={sorted(runs)[95]:.1f}us, paced first frame={wall:.2f}ms")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("mode", choices=("test", "demo", "bench"))
    {"test": check, "demo": demo, "bench": bench}[cli.parse_args().mode]()
