"""Loopback stand-in for Hume's two streaming TTS endpoints. Synthetic audio only.

The model it assumes, for every design alike: each piece of text takes LATENCY_MS
to start, then audio is produced SPEEDUP times faster than it plays.
The network is emulated: `rtt` delays every direction by half, and a new
connection costs two round trips (TCP and TLS 1.3) before its first request.
"""
import argparse
import asyncio
import base64
import collections
import http
import json
import ssl
import uuid
from urllib.parse import parse_qs, urlsplit

from websockets.asyncio.server import serve

import speech

CHUNK_MS = 100
stats = collections.defaultdict(lambda: {"connections": 0, "requests": 0, "generated_ms": 0})
drops = collections.Counter()


class Link:
    """One direction of a connection: delivers in order after half a round trip."""

    def __init__(self, delay, deliver):
        self.delay, self.deliver, self.queue = delay, deliver, asyncio.Queue()
        self.task = asyncio.create_task(self.pump())

    def put(self, item):
        self.queue.put_nowait((asyncio.get_running_loop().time() + self.delay, item))

    async def pump(self):
        loop = asyncio.get_running_loop()
        while True:
            due, item = await self.queue.get()
            await asyncio.sleep(max(0, due - loop.time()))
            if item is None:
                return
            await self.deliver(item)

    async def drain(self):
        self.put(None)
        await self.task


def options(headers):
    return dict(p.split("=") for p in headers.get("x-bench", "").split(";") if p)


async def synthesize(text, opts, sid, args):
    """Yields the wire messages of one snippet at model speed."""
    snippet, generation = str(uuid.uuid4()), str(uuid.uuid4())
    base = {"request_id": "r", "generation_id": generation, "snippet_id": snippet}
    await asyncio.sleep(args.latency_ms / 1000)
    words, pcm, stamps = speech.spoken_words(text), speech.array.array("h"), []
    for word, _ in words:
        begin = len(pcm) * 1000 // speech.RATE
        stamps.append({"type": "word", "text": word, "time": {"begin": begin, "end": begin + speech.tone_ms(word)}})
        pcm += speech.word_pcm(word)
    raw, size = pcm.tobytes(), 2 * speech.RATE * CHUNK_MS // 1000
    pieces = [raw[i : i + size] for i in range(0, len(raw), size)] or [b""]
    due = asyncio.get_running_loop().time()
    for i, piece in enumerate(pieces):
        due += CHUNK_MS / 1000 / args.speedup
        await asyncio.sleep(max(0, due - asyncio.get_running_loop().time()))
        stats[sid]["generated_ms"] += len(piece) * 1000 // (2 * speech.RATE)
        while stamps and stamps[0]["time"]["end"] <= (i + 1) * CHUNK_MS:
            stamp = stamps.pop(0)
            if "nostamps" not in opts:
                yield base | {"type": "timestamp", "timestamp": stamp}
        yield base | {
            "type": "audio", "audio": base64.b64encode(piece).decode(), "audio_format": "pcm",
            "chunk_index": i, "is_last_chunk": i == len(pieces) - 1, "text": text, "utterance_index": 0,
        }


def should_drop(opts, sid):
    """Cuts the first connection after `drop` messages."""
    if "drop" not in opts:
        return False
    drops[sid] += 1
    return drops[sid] == int(opts["drop"])


async def websocket(ws, args):
    opts = options(ws.request.headers)
    sid, half = opts.get("sid", ""), int(opts.get("rtt", 0)) / 2000
    query = parse_qs(urlsplit(ws.request.path).query)
    assert urlsplit(ws.request.path).path == "/v0/tts/stream/input", ws.request.path
    assert query["format_type"] == ["pcm"] and query["no_binary"] == ["true"], query
    stats[sid]["connections"] += 1
    down = Link(half, ws.send)
    work = asyncio.Queue()

    async def arrive(raw):
        message = json.loads(raw)
        assert set(message) <= {"text", "voice", "description", "speed", "trailing_silence", "flush", "close"}
        work.put_nowait(message)

    up = Link(half, arrive)

    async def speak():
        text = ""
        while True:
            message = await work.get()
            text += message.get("text", "")
            if text.strip() and (message.get("flush") or message.get("close")):
                async for out in synthesize(text, opts, sid, args):
                    if should_drop(opts, sid):
                        ws.transport.abort()
                        return
                    down.put(json.dumps(out))
                text = ""
            if message.get("close"):
                await down.drain()
                await ws.close()
                return

    speaker = asyncio.create_task(speak())
    try:
        async for raw in ws:
            stats[sid]["requests"] += 1
            up.put(raw)
    except Exception:
        pass
    for task in (speaker, up.task, down.task):
        task.cancel()


async def handshake(connection, request):
    opts = options(request.headers)
    if request.headers.get("x-hume-api-key") != "synthetic-key" or "refuse" in opts:
        return connection.respond(http.HTTPStatus.UNAUTHORIZED, "bad key\n")
    await asyncio.sleep(3 * int(opts.get("rtt", 0)) / 1000)


async def http_connection(reader, writer, args):
    fresh = True
    try:
        while True:
            head = (await reader.readuntil(b"\r\n\r\n")).decode()
            line, *rest = head.strip().split("\r\n")
            method, path, _ = line.split(" ")
            headers = {k.lower(): v for k, v in (h.split(": ", 1) for h in rest)}
            body = await reader.readexactly(int(headers.get("content-length", 0)))
            if path == "/stats":
                payload = json.dumps(stats).encode()
                writer.write(b"HTTP/1.1 200 OK\r\ncontent-length: %d\r\n\r\n" % len(payload) + payload)
                await writer.drain()
                continue
            opts = options(headers)
            sid, half = opts.get("sid", ""), int(opts.get("rtt", 0)) / 2000
            stats[sid]["connections"] += fresh
            await asyncio.sleep(half * (5 if fresh else 1))
            fresh = False
            if method == "GET":
                await asyncio.sleep(half)
                writer.write(b"HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
                continue
            stats[sid]["requests"] += 1
            assert path == "/v0/tts/stream/json" and headers["x-hume-api-key"] == "synthetic-key"

            async def deliver(data):
                writer.write(data)
                await writer.drain()

            down = Link(half, deliver)
            down.put(b"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n")
            for utterance in json.loads(body)["utterances"]:
                async for out in synthesize(utterance["text"], opts, sid, args):
                    if writer.is_closing() or reader.at_eof():
                        down.task.cancel()
                        return
                    if should_drop(opts, sid):
                        writer.transport.abort()
                        return
                    data = json.dumps(out).encode() + b"\n"
                    down.put(b"%x\r\n%s\r\n" % (len(data), data))
            down.put(b"0\r\n\r\n")
            await down.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--ws-port", type=int, default=8791)
    p.add_argument("--http-port", type=int, default=8792)
    p.add_argument("--wss-port", type=int, default=8793)
    p.add_argument("--cert")
    p.add_argument("--key")
    p.add_argument("--latency-ms", type=int, default=150)
    p.add_argument("--speedup", type=float, default=4)
    args = p.parse_args()
    serving = dict(process_request=handshake, compression=None, max_queue=None)
    async with serve(lambda ws: websocket(ws, args), "127.0.0.1", args.ws_port, **serving):
        server = await asyncio.start_server(lambda r, w: http_connection(r, w, args), "127.0.0.1", args.http_port, limit=2**20)
        if args.cert:
            tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
            tls.load_cert_chain(args.cert, args.key)
            await serve(lambda ws: websocket(ws, args), "127.0.0.1", args.wss_port, ssl=tls, **serving)
        print("ready", flush=True)
        await server.serve_forever()


asyncio.run(main())
