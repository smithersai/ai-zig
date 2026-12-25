"""Local stand-in for DeepSeek that replays recorded replies and cuts connections.

It models the documented prefix-completion contract: under /beta, a trailing
assistant message with "prefix": true is continued. A prefix that is not an exact
prefix of the recording is rejected with 400, so a client cannot pass by luck.

Settings are the first path segment, for example
http://127.0.0.1:PORT/id=a,fix=text,hazard=0.005,seed=1/beta
"""
import http.server
import json
import pathlib
import random
import socket
import struct
import threading
import time

FIXTURES = pathlib.Path(__file__).resolve().parents[2] / "packages/deepseek/src/chat/__fixtures__"
DEFAULTS = {"fix": "text", "hazard": "0", "seed": "0", "cuts": "", "how": "rst", "mode": "strict",
            "status": "", "ttft": "0", "tok": "0"}


class Recording:
    """events: (reasoning, text, tool_calls) per token, plus the finish reason."""

    def __init__(self, name):
        self.events, self.finish = [], "stop"
        if name.startswith("long"):
            self.events = [("", f"item {i}, " if i % 20 else f"\n{i}. ", None) for i in range(int(name[4:]))]
            return
        for line in (FIXTURES / f"deepseek-{name}.chunks.txt").read_text().splitlines():
            choice = json.loads(line)["choices"][0]
            delta = choice["delta"]
            event = (delta.get("reasoning_content") or "", delta.get("content") or "", delta.get("tool_calls"))
            if any(event):
                self.events.append(event)
            self.finish = choice["finish_reason"] or self.finish

    def reply(self):
        tools = {}
        for _, _, calls in self.events:
            for call in calls or []:
                tool = tools.setdefault(call["index"], {"id": "", "name": "", "input": ""})
                tool["id"] += call.get("id") or ""
                tool["name"] += call["function"].get("name") or ""
                tool["input"] += call["function"].get("arguments") or ""
        return {"reasoning": "".join(e[0] for e in self.events), "text": "".join(e[1] for e in self.events),
                "tools": list(tools.values())}

    def resume_at(self, reasoning, text):
        """Index of the first event after the prefix, or None if it does not match."""
        seen_reasoning = seen_text = ""
        for i, (r, t, _) in enumerate(self.events):
            if (seen_reasoning, seen_text) == (reasoning, text):
                return i
            seen_reasoning += r
            seen_text += t
        return len(self.events) if (seen_reasoning, seen_text) == (reasoning, text) else None


class Replay:
    def __init__(self):
        self.recordings, self.stats, self.lock = {}, {}, threading.Lock()
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def do_POST(self):
                try:
                    owner.serve(self)
                except (BrokenPipeError, ConnectionResetError):
                    self.close_connection = True

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads, request_queue_size = True, 256

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_port
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def recording(self, name):
        with self.lock:
            if name not in self.recordings:
                self.recordings[name] = Recording(name)
            return self.recordings[name]

    def url(self, **settings):
        return f"http://127.0.0.1:{self.port}/" + ",".join(f"{k}={v}" for k, v in settings.items()) + "/beta"

    def serve(self, h):
        body = json.loads(h.rfile.read(int(h.headers["Content-Length"])))
        _, settings, rest = h.path.split("/", 2)
        cfg = DEFAULTS | dict(pair.split("=") for pair in settings.split(","))
        with self.lock:
            stats = self.stats.setdefault(cfg["id"], {"requests": 0, "generated": 0, "max_tokens": []})
            attempt = stats["requests"]
            stats["requests"] += 1
            stats["max_tokens"].append(body.get("max_tokens"))
        h.close_connection = True
        rec = self.recording(cfg["fix"])

        statuses = [s for s in cfg["status"].split("-") if s]
        if attempt < len(statuses) and statuses[attempt] != "200":
            return self.refuse(h, int(statuses[attempt]), "scheduled")

        start, last = 0, body["messages"][-1]
        if last.get("prefix"):
            if not rest.startswith("beta/") or last["role"] != "assistant":
                return self.refuse(h, 400, "prefix needs /beta and an assistant message")
            if cfg["mode"] == "strict":
                start = rec.resume_at(last.get("reasoning_content") or "", last["content"])
                if start is None:
                    return self.refuse(h, 400, "prefix does not match the recording")

        events, finish = rec.events[start:], rec.finish
        if body.get("max_tokens") is not None and body["max_tokens"] < len(events):
            events, finish = events[: body["max_tokens"]], "length"

        # The same seed and attempt draw the same connection lifetime for every client.
        cuts = [int(c) for c in cfg["cuts"].split("-") if c]
        hazard = float(cfg["hazard"])
        life = None
        if attempt < len(cuts):
            life = cuts[attempt]
        elif hazard:
            life = int(random.Random(f"{cfg['seed']}/{attempt}").expovariate(hazard))
        if life is not None and life >= len(events):
            life = None

        ttft, tok = float(cfg["ttft"]) / 1000, float(cfg["tok"]) / 1000
        usage = {"prompt_tokens": 18, "completion_tokens": len(events)}
        due = time.monotonic() + ttft
        if not body.get("stream"):
            sent = len(events) if life is None else life
            time.sleep(ttft + tok * sent)
            self.count(stats, sent)
            if life is not None:
                return self.reset(h)
            reply = rec.reply()
            message = {"role": "assistant", "content": reply["text"], "reasoning_content": reply["reasoning"]}
            if reply["tools"]:
                message["tool_calls"] = [{"id": t["id"], "type": "function", "function": {
                    "name": t["name"], "arguments": t["input"]}} for t in reply["tools"]]
            data = json.dumps({"id": "r", "choices": [{"index": 0, "message": message, "finish_reason": finish}],
                               "usage": usage}).encode()
            h.send_response(200)
            h.send_header("Content-Length", str(len(data)))
            h.end_headers()
            h.wfile.write(data)
            return

        h.send_response(200)
        h.send_header("Content-Type", "text/event-stream")
        h.send_header("Transfer-Encoding", "chunked")
        h.end_headers()
        for i, (r, t, calls) in enumerate(events):
            due += tok if i else 0
            time.sleep(max(0, due - time.monotonic()))
            if i == life:
                if cfg["how"] == "busy":
                    self.send(h, {}, "insufficient_system_resource")
                elif cfg["how"] == "stall":
                    time.sleep(60)
                elif cfg["how"] == "garbage":
                    self.write(h, b"data: {not json}\n\n")
                elif cfg["how"] == "mid":
                    self.write(h, self.event({"content": t, "reasoning_content": r}, None)[:-20])
                if cfg["how"] in ("eof", "busy", "garbage"):
                    h.wfile.write(b"0\r\n\r\n")
                    return
                return self.reset(h)
            delta = {"content": t or None, "reasoning_content": r or None}
            if calls:
                delta["tool_calls"] = calls
            self.send(h, delta, None)
            self.count(stats, 1)
        self.send(h, {"content": ""}, finish, usage)
        self.write(h, b"data: [DONE]\n\n")
        h.wfile.write(b"0\r\n\r\n")

    def count(self, stats, n):
        with self.lock:
            stats["generated"] += n

    @staticmethod
    def event(delta, finish, usage=None):
        choice = {"index": 0, "delta": delta, "finish_reason": finish}
        return b"data: " + json.dumps({"id": "r", "choices": [choice], "usage": usage}).encode() + b"\n\n"

    def send(self, h, delta, finish, usage=None):
        self.write(h, self.event(delta, finish, usage))

    @staticmethod
    def write(h, data):
        h.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
        h.wfile.flush()

    @staticmethod
    def refuse(h, status, reason):
        data = json.dumps({"error": {"message": reason}}).encode()
        h.send_response(status)
        h.send_header("Content-Length", str(len(data)))
        h.end_headers()
        h.wfile.write(data)

    @staticmethod
    def reset(h):
        h.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        # The file object holds the descriptor open until it is closed too.
        h.rfile.close()
        h.connection.close()
