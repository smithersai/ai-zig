"""Local stand-in for Deepgram's /v1/listen, HTTP and WebSocket, stdlib only.

It decodes the audio it actually receives: `runs.py` renders each word as a pure
tone, so lost, repeated or cut audio shows up as lost, repeated or cut words. It
measures delivery, not speech recognition accuracy.
"""
import argparse, asyncio, base64, hashlib, json, ssl, struct, time
from urllib.parse import parse_qsl

RATE, FRAME = 16000, 640  # 20 ms of linear16
WORDS = ("amber basket candle dinner engine forest garden hammer island jacket kettle ladder "
         "market needle orange pencil quarter ribbon silver table umbrella valley window yellow "
         "zebra bridge copper dragonfly evening feather glacier harbor").split()
WORD_FRAMES, SPOKEN_ENOUGH = 15, 10


def cycles(index):
    return 6 + 3 * index


class Recognizer:
    """Turns 20 ms frames into words. A tone cut below 200 ms becomes '[cut]'."""

    def __init__(self, endpoint=0.3):
        self.rest, self.frames, self.run, self.words = b"", 0, [], []
        self.window, self.quiet, self.endpoint = 0, 0, endpoint

    def feed(self, pcm):
        self.rest += pcm
        while len(self.rest) >= FRAME:
            samples = struct.unpack("<320h", self.rest[:FRAME])
            self.rest = self.rest[FRAME:]
            up = sum(a < 0 <= b for a, b in zip(samples, samples[1:]))
            loud = max(samples) > 1000
            index = min(max(round((up - 6) / 3), 0), len(WORDS) - 1) if loud else None
            if index is None or (self.run and index != self.run[-1] and len(self.run) >= WORD_FRAMES):
                self.close_run()
            if index is not None:
                self.run.append(index)
            self.quiet = self.quiet + 1 if index is None else 0
            self.frames += 1
            yield

    def close_run(self):
        if len(self.run) >= 4:
            text = WORDS[max(set(self.run), key=self.run.count)] if len(self.run) >= SPOKEN_ENOUGH else "[cut]"
            start = (self.frames - len(self.run)) / 50
            self.words.append({"word": text, "start": start, "end": self.frames / 50, "confidence": 0.99})
        self.run = []

    def boundary(self):
        """End frame of a window that can be finalized now, else None."""
        if self.words and self.quiet >= self.endpoint * 50:
            return self.frames
        if self.frames - self.window >= 250:
            return self.frames - len(self.run)

    def take(self, end):
        out = self.words, self.window / 50, (end - self.window) / 50
        self.words, self.window = [], end
        return out


class Server:
    def __init__(self, a):
        self.a, self.t0, self.conns = a, None, set()
        self.stats = {"billed_seconds": 0.0, "requests": 0, "refused": 0, "keepalives": 0, "idle_closes": 0,
                      "max_catchup_rate": 0.0, "violations": []}

    def now(self):
        return time.monotonic() - self.t0 if self.t0 is not None else -1.0

    def start(self):
        self.t0 = time.monotonic()
        loop = asyncio.get_running_loop()
        for f in self.a.fault:
            kind, _, arg = f.partition("@")
            at, _, length = arg.partition("+")
            if kind in ("drop", "outage"):
                loop.call_later(float(at), self.drop_all)
            elif kind == "stall":
                loop.call_later(float(at), self.stall_all)
        self.outages = [(float(x.split("@")[1].split("+")[0]), float(x.split("+")[1])) for x in self.a.fault if x.startswith("outage")]

    def drop_all(self):
        for c in list(self.conns):
            c.transport.abort()

    def stall_all(self):
        for c in list(self.conns):
            c.stalled = True

    def in_outage(self):
        return self.t0 is not None and any(s <= self.now() < s + d for s, d in self.outages)


class Conn(asyncio.Protocol):
    def __init__(self, server):
        self.s, self.a, self.buf, self.ws, self.stalled, self.closed = server, server.a, bytearray(), None, False, False
        self.queue_until = 0.0

    def connection_made(self, transport):
        self.transport, self.loop = transport, asyncio.get_running_loop()
        if self.s.in_outage():
            self.s.stats["refused"] += 1
            self.closed = True
            return transport.abort()
        self.s.conns.add(self)

    def connection_lost(self, exc):
        self.closed = True
        self.s.conns.discard(self)

    def data_received(self, data):
        self.loop.call_later(self.a.one_way, self.handle, data)

    def send(self, data, compute=0.0, close=False):
        # One FIFO link: a later message never overtakes an earlier one.
        self.queue_until = at = max(self.queue_until, self.loop.time() + compute + self.a.one_way)
        self.loop.call_at(at, self.deliver, data, close)

    def deliver(self, data, close):
        if self.closed or self.stalled:
            return
        self.transport.write(data)
        if close:
            self.transport.close()

    def handle(self, data):
        if self.closed or self.stalled:
            return
        self.buf += data
        self.ws_frames() if self.ws else self.http()

    # -- HTTP ------------------------------------------------------------
    def http(self):
        while b"\r\n\r\n" in self.buf and not self.ws:
            head, _, rest = bytes(self.buf).partition(b"\r\n\r\n")
            lines = head.decode("latin1").split("\r\n")
            headers = {k.lower(): v.strip() for k, _, v in (x.partition(":") for x in lines[1:])}
            size = int(headers.get("content-length", 0))
            if len(rest) < size:
                return
            self.buf = bytearray(rest[size:])
            parts = lines[0].split(" ")
            if len(parts) != 3:
                self.s.stats["violations"].append("malformed request line")
                return self.reply(400, {"err_msg": "bad request line"})
            method, target, _ = parts
            path, _, query = target.partition("?")
            if path == "/__start":
                self.s.start()
                return self.reply(200, {})
            if path == "/__stats":
                return self.reply(200, self.s.stats)
            if headers.get("authorization") != "Token test-key":
                return self.reply(401, {"err_code": "INVALID_AUTH"})
            params = dict(parse_qsl(query))
            if path != "/v1/listen" or params.get("encoding") != "linear16" or params.get("sample_rate") != str(RATE):
                self.s.stats["violations"].append("bad target " + target)
                return self.reply(400, {"err_msg": "bad target"})
            self.s.stats["requests"] += 1
            if headers.get("upgrade", "").lower() == "websocket":
                return self.upgrade(headers, params)
            self.prerecorded(rest[:size])

    def reply(self, status, body, compute=0.0):
        data = json.dumps(body).encode()
        self.send(b"HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s" % (status, len(data), data), compute)

    def prerecorded(self, pcm):
        r = Recognizer()
        for _ in r.feed(pcm):
            pass
        r.close_run()
        seconds = len(pcm) / (2 * RATE)
        self.s.stats["billed_seconds"] += seconds
        alt = {"transcript": " ".join(w["word"] for w in r.words), "confidence": 0.99, "words": r.words}
        self.reply(200, {"metadata": {"duration": seconds}, "results": {"channels": [{"alternatives": [alt]}]}},
                   self.a.compute + seconds / 100)

    # -- WebSocket -------------------------------------------------------
    def upgrade(self, headers, params):
        if params.get("keywords") != "R&D budget:2":
            self.s.stats["violations"].append("keywords arrived as %r" % params.get("keywords"))
        key = headers["sec-websocket-key"]
        accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        self.send(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n" % accept).encode())
        self.ws, self.since_emit, self.opened, self.last_data = Recognizer(), 0, self.loop.time(), self.loop.time()
        self.count = 0
        self.watch()
        self.ws_frames()

    def watch(self):
        if self.closed or self.stalled:
            return
        if self.loop.time() - self.last_data > self.a.idle:
            self.s.stats["idle_closes"] += 1
            return self.ws_send(8, struct.pack(">H", 1011) + b"NET-0001", close=True)
        self.loop.call_later(0.25, self.watch)

    def ws_send(self, op, payload, compute=0.0, close=False):
        def frame(b0, p):
            n = len(p)
            return bytes([b0, n]) + p if n < 126 else bytes([b0, 126]) + struct.pack(">H", n) + p
        self.count += 1
        if op == 1 and self.count % 7 == 0:  # exercise fragmentation and server pings
            half = len(payload) // 2
            data = frame(0x01, payload[:half]) + frame(0x89, b"hi") + frame(0x80, payload[half:])
        else:
            data = frame(0x80 | op, payload)
        self.send(data, compute, close)

    def ws_frames(self):
        while not self.closed:
            b = self.buf
            if len(b) < 2:
                return
            op, n, off = b[0] & 15, b[1] & 127, 2
            if not b[1] & 128:
                self.s.stats["violations"].append("unmasked client frame")
                return self.transport.abort()
            if n >= 126:
                size = 2 if n == 126 else 8
                if len(b) < 2 + size:
                    return
                n, off = int.from_bytes(b[2:2 + size], "big"), 2 + size
            if len(b) < off + 4 + n:
                return
            mask, body = b[off:off + 4], bytes(b[off + 4:off + 4 + n])
            del b[:off + 4 + n]
            pad = (bytes(mask) * (n // 4 + 1))[:n]
            body = (int.from_bytes(body, "big") ^ int.from_bytes(pad, "big")).to_bytes(n, "big")
            if op == 2:
                self.audio(body)
            elif op == 9:
                self.ws_send(10, body)
            elif op == 1:
                kind = json.loads(body)["type"]
                if kind == "KeepAlive":
                    self.last_data = self.loop.time()
                    self.s.stats["keepalives"] += 1
                elif kind == "Finalize":
                    self.ws.close_run()
                    self.results(self.ws.frames, True)
                elif kind == "CloseStream":
                    self.ws.close_run()
                    self.results(self.ws.frames, True)
                    self.ws_send(1, json.dumps({"type": "Metadata", "channels": 1, "duration": self.ws.frames / 50}).encode(), self.a.compute)
                    self.ws_send(8, struct.pack(">H", 1000), self.a.compute, close=True)

    def audio(self, pcm):
        self.last_data = now = self.loop.time()
        self.s.stats["billed_seconds"] += len(pcm) / (2 * RATE)
        for _ in self.ws.feed(pcm):
            self.since_emit += 1
            end = self.ws.boundary()
            if end is not None:
                self.results(end, True)
            elif self.since_emit >= self.a.emit * 50 and self.ws.words:
                self.results(self.ws.frames, False)
        if now - self.opened > 1:
            self.s.stats["max_catchup_rate"] = max(self.s.stats["max_catchup_rate"], self.ws.frames / 50 / (now - self.opened))

    def results(self, end, final):
        self.since_emit = 0
        if final:
            words, start, duration = self.ws.take(end)
        else:
            words, start, duration = list(self.ws.words), self.ws.window / 50, (end - self.ws.window) / 50
        alt = {"transcript": " ".join(w["word"] for w in words), "confidence": 0.99, "words": words}
        self.ws_send(1, json.dumps({"type": "Results", "channel_index": [0, 1], "start": start, "duration": duration,
                                    "is_final": final, "speech_final": final, "channel": {"alternatives": [alt]}}).encode(), self.a.compute)


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8080)
    p.add_argument("--one-way", type=float, default=0.04, help="network delay in each direction, seconds")
    p.add_argument("--compute", type=float, default=0.1, help="recognizer delay per result, seconds")
    p.add_argument("--emit", type=float, default=0.25, help="audio seconds between interim results")
    p.add_argument("--idle", type=float, default=10.0, help="close after this long without audio or KeepAlive")
    p.add_argument("--fault", action="append", default=[], help="drop@T, stall@T or outage@T+SECONDS")
    p.add_argument("--tls-cert")
    p.add_argument("--tls-key")
    a = p.parse_args()
    tls = None
    if a.tls_cert:
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(a.tls_cert, a.tls_key)
    server = Server(a)
    listener = await asyncio.get_running_loop().create_server(lambda: Conn(server), "127.0.0.1", a.port, ssl=tls)
    print("listening", listener.sockets[0].getsockname()[1], flush=True)
    await listener.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
