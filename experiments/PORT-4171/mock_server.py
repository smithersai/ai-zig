"""Loopback-only synthetic chat-completions server for PORT-4171.

The request's model name selects the behaviour. "agent" streams 12 text tokens and
three tool calls of 60 argument tokens at a fixed rate; without "stream" the same
message is returned once it would have been fully generated.
Usage: python3 -I mock_server.py PORT [TOKENS_PER_SECOND]
"""
import gzip
import json
import socket
import struct
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FIRST_TOKEN = 0.080
RATE = float(sys.argv[2]) if len(sys.argv) > 2 else 200.0
TOOLS, ARG_TOKENS = 3, 60
USAGE = {"prompt_tokens": 100, "completion_tokens": 12 + TOOLS * ARG_TOKENS}


def deltas():
    for i in range(12):
        yield {"content": f"word{i} "}
    for t in range(TOOLS):
        for i in range(ARG_TOKENS):
            text = '{"path":"' if i == 0 else '"}' if i == ARG_TOKENS - 1 else f"p{i}/"
            call = {"index": t, "function": {"arguments": text}}
            if i == 0:
                call.update(id=f"call_{t}", type="function")
                call["function"]["name"] = "read_file"
            yield {"tool_calls": [call]}


def event(delta, finish=None, **extra):
    choice = {"index": 0, "delta": delta, "finish_reason": finish}
    body = {"id": "synthetic", "object": "chat.completion.chunk", "created": 0, "model": "mock", "choices": [choice], **extra}
    return b"data: " + json.dumps(body).encode() + b"\n\n"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def head(self, status, kind, **headers):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()

    def chunk(self, data):
        self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))

    def do_POST(self):
        self.close_connection = True
        self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        mode, start = request["model"], time.monotonic()
        if mode == "429":
            body = b'{"error":{"message":"rate limited"}}'
            self.head(429, "application/json", Content_Length=str(len(body)))
            return self.wfile.write(body)
        if not request.get("stream"):
            return self.whole(start)

        events = [event(d) for d in deltas()]
        tail = [event({}, "tool_calls", usage=USAGE), b"data: [DONE]\n\n"]
        if mode == "gzip":
            body = gzip.compress(b"".join(events + tail))
            self.head(200, "text/event-stream", Content_Encoding="gzip", Content_Length=str(len(body)))
            return self.wfile.write(body)
        if mode == "close":  # no length and no chunking: a cut looks like a normal end
            self.head(200, "text/event-stream", Connection="close")
            return self.wfile.write(b"".join(events[:40]))
        self.head(200, "text/event-stream", Transfer_Encoding="chunked")
        if mode == "reset":
            self.chunk(b"".join(events[:40]))
            self.wfile.flush()
            time.sleep(0.05)
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            return self.connection.close()
        if mode == "inband":
            self.chunk(events[0] + b'data: {"error":{"message":"overloaded"}}\n\n')
        elif mode == "dribble":  # one byte per chunk, CRLF line endings
            for byte in b"".join(events + tail).replace(b"\n", b"\r\n"):
                self.chunk(bytes([byte]))
        else:
            for i, data in enumerate(events):
                self.wait(start, i)
                self.chunk(data)
            self.chunk(b"".join(tail))
        self.wfile.write(b"0\r\n\r\n")

    @staticmethod
    def wait(start, tokens):
        delay = start + FIRST_TOKEN + tokens / RATE - time.monotonic()
        if delay > 0:
            time.sleep(delay)

    def whole(self, start):
        text, calls, count = "", {}, 0
        for d in deltas():
            count += 1
            text += d.get("content", "")
            for c in d.get("tool_calls", []):
                call = calls.setdefault(c["index"], {"id": c.get("id"), "type": "function", "function": {"name": c["function"].get("name"), "arguments": ""}})
                call["function"]["arguments"] += c["function"]["arguments"]
        self.wait(start, count - 1)
        message = {"role": "assistant", "content": text, "tool_calls": list(calls.values())}
        body = json.dumps({"id": "synthetic", "model": "mock", "choices": [{"index": 0, "message": message, "finish_reason": "tool_calls"}], "usage": USAGE}).encode()
        self.head(200, "application/json", Content_Length=str(len(body)))
        self.wfile.write(body)


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
