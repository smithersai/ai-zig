"""Build, test and measure the PORT-4176 Groq agent-turn experiment.

  python3 experiments/PORT-4176/run.py --zig /path/to/zig --out /tmp/port-4176

Everything talks to a synthetic Chat Completions server on 127.0.0.1; no request
leaves the machine. The server paces tokens at --tps. A base URL of /c<N>/ makes
it hold each NEW connection for N ms, which models TCP+TLS setup: it is not a
measurement of a real network.
"""

import argparse
import json
import os
import pathlib
import random
import socketserver
import statistics
import subprocess
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
HERE = pathlib.Path(__file__).resolve().parent
TPS = 500.0
CHARS_PER_TOKEN = 4
STATS = {"connections": 0, "requests": 0}
LOCK = threading.Lock()


def call(i, key, ms, name="lookup", pad=120):
    args = json.dumps({"pad": 'q"}{' + "x" * pad, "key": key, "ms": ms})
    return {"index": i, "id": f"call_{key}", "type": "function",
            "function": {"name": name, "arguments": args}}


def reads(*latencies, **kw):
    return [call(i, f"k{i}", ms, **kw) for i, ms in enumerate(latencies)]


# First-turn tool calls. Every scenario then answers in text on the next turn.
SCENARIOS = {
    "text": [],
    "parallel": reads(120, 120, 120, 120),
    "slow_first": reads(400, 20, 20, 20),
    "slow_last": reads(20, 20, 20, 400),
    "whole": reads(120, 120, 120, 120),
    "burst": reads(120, 120, 120, 120),
    "fragments": reads(120, 120, 120, 120),
    "mixed": [],  # redrawn for every iteration, see mixed_latencies
    "chain": reads(20, pad=0),
    "stale": reads(20, pad=0),
    "err_mid": reads(20, 20),
    "truncated": reads(20, 20),
    "length": reads(20, 20),
    "side_effect_error": [call(0, "k0", 0, name="commit")],
    "side_effect_ok": [call(0, "k0", 0, name="commit")],
    "bad_args": reads(20),
    "http_429": [],
}
CHAIN_STEPS = 6


def mixed_latencies(seed):
    """Four tools with skewed latencies (log-normal, median 100 ms) in random order."""
    rng = random.Random(seed)
    return [min(1500, round(100 * rng.lognormvariate(0, 1))) for _ in range(4)]


def answer(scenario, messages):
    """The final text depends on every tool result, in order."""
    outputs = [m["content"] for m in messages if m["role"] == "tool"]
    body = "|".join(outputs) if outputs else "word " * 150
    return f"[{scenario}] {body}"


def expected(scenario):
    n = {"chain": CHAIN_STEPS}.get(scenario)
    keys = [f"k{i}" for i in range(n)] if n else \
        [json.loads(c["function"]["arguments"])["key"] for c in SCENARIOS[scenario]]
    return answer(scenario, [{"role": "tool", "content": f"value:{k}"} for k in keys])


class Handler(socketserver.StreamRequestHandler):
    disable_nagle_algorithm = True

    def handle(self):
        try:
            self.serve()
        except (ConnectionResetError, BrokenPipeError):
            pass  # A client that has seen enough hangs up; that is under test.

    def serve(self):
        with LOCK:
            STATS["connections"] += 1
        fresh = True
        while True:
            request_line = self.rfile.readline()
            if not request_line:
                return
            headers = {}
            while (line := self.rfile.readline()) not in (b"\r\n", b""):
                name, _, value = line.decode().partition(":")
                headers[name.lower()] = value.strip()
            body = json.loads(self.rfile.read(int(headers["content-length"])))
            with LOCK:
                STATS["requests"] += 1
            if fresh:
                time.sleep(int(request_line.split(b"/")[1][1:]) / 1000)
                fresh = False
            if not self.respond(body) or headers.get("connection") == "close":
                return

    def send(self, data):
        self.wfile.write(data)
        self.wfile.flush()

    def head(self, status, extra):
        self.send(f"HTTP/1.1 {status}\r\nContent-Type: {extra}\r\n".encode())

    def respond(self, body):
        scenario, messages = body["model"], body["messages"]
        done = [m for m in messages if m["role"] == "tool"]
        if scenario == "http_429":
            data = b'{"error":{"message":"synthetic rate limit"}}'
            self.head("429 Too Many Requests", f"application/json\r\nContent-Length: {len(data)}\r\n")
            self.send(data)
            return True
        calls = SCENARIOS[scenario]
        if scenario == "chain":
            calls = [call(0, f"k{len(done)}", 20, pad=0)] if len(done) < CHAIN_STEPS else []
        elif done:
            calls = []
        text = "" if calls else answer(scenario, messages)
        if body.get("stream"):
            return self.stream(scenario, calls, text)
        # A non-streaming response is sent once all tokens are generated.
        chars = len(text) + sum(len(c["function"]["arguments"]) for c in calls)
        time.sleep(chars / CHARS_PER_TOKEN / TPS)
        message = {"role": "assistant", "content": text or None}
        if calls:
            message["tool_calls"] = calls
        data = json.dumps({"id": "r", "model": scenario, "choices": [
            {"index": 0, "message": message, "finish_reason": "tool_calls" if calls else "stop"}]}).encode()
        self.head("200 OK", f"application/json\r\nContent-Length: {len(data)}\r\n")
        self.send(data)
        return scenario != "stale"

    def stream(self, scenario, calls, text):
        self.head("200 OK", "text/event-stream\r\nTransfer-Encoding: chunked\r\n")
        deadline = time.perf_counter()

        def pace(chars):
            nonlocal deadline
            deadline += chars / CHARS_PER_TOKEN / TPS
            time.sleep(max(0, deadline - time.perf_counter()))

        def raw(payload):
            data = payload.encode()
            frame = b"%x\r\n%s\r\n" % (len(data), data)
            step = 7 if scenario == "fragments" else len(frame)
            for i in range(0, len(frame), step):
                self.send(frame[i:i + step])

        def event(delta=None, finish=None, **extra):
            choices = [] if delta is None else [{"index": 0, "delta": delta, "finish_reason": finish}]
            raw("data: " + json.dumps({"id": "r", "model": scenario, "choices": choices, **extra}) + "\n\n")

        event({"role": "assistant", "content": None})
        for i in range(0, len(text), CHARS_PER_TOKEN):
            pace(CHARS_PER_TOKEN)
            event({"content": text[i:i + CHARS_PER_TOKEN]})
        if scenario == "burst" and calls:
            pace(sum(len(c["function"]["arguments"]) for c in calls))
            event({"tool_calls": calls})
        elif scenario == "whole":
            for c in calls:
                pace(len(c["function"]["arguments"]))
                event({"tool_calls": [c]})
        else:
            for c in calls:
                args = c["function"]["arguments"]
                if scenario == "bad_args":
                    args = "{oops}"
                elif scenario == "length" and c["index"] == 1:
                    args = args[:-9]
                event({"tool_calls": [{**c, "function": {"name": c["function"]["name"], "arguments": ""}}]})
                for i in range(0, len(args), CHARS_PER_TOKEN):
                    pace(CHARS_PER_TOKEN)
                    event({"tool_calls": [{"index": c["index"], "function": {"arguments": args[i:i + CHARS_PER_TOKEN]}}]})
        if scenario in ("err_mid", "side_effect_error") and calls:
            raw('data: {"error":{"message":"synthetic failure"}}\n\n')
        elif scenario == "truncated" and calls:
            return False
        else:
            event({}, "length" if scenario == "length" else "tool_calls" if calls else "stop")
            event(x_groq={"usage": {"prompt_tokens": 1, "completion_tokens": 1}})
        raw("data: [DONE]\n\n")
        self.send(b"0\r\n\r\n")
        # "stale": drop the keep-alive connection without announcing it.
        return scenario != "stale"


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64


def zig_modules(root_file, *root_deps):
    """Module flags for zig; it rejects modules that nothing imports."""
    pkg = ROOT / "packages"
    std = ["--dep", "provider", "--dep", "provider-utils"]
    out = [flag for dep in root_deps for flag in ("--dep", dep)] + [f"-Mroot={root_file}"]
    out += [f"-Mprovider={pkg}/provider/src/index.zig",
            "--dep", "provider", f"-Mprovider-utils={pkg}/provider-utils/src/index.zig"]
    if "groq" in root_deps:
        out += [*std, f"-Mopenai-compatible={pkg}/openai-compatible/src/index.zig",
                *std, "--dep", "openai-compatible", f"-Mgroq={pkg}/groq/src/index.zig"]
    return out


def zig(args, out, *command):
    cache = ["--cache-dir", str(out / "cache"), "-lc", "-j2"]
    subprocess.run([args.zig, command[0], *cache, *command[1:]], check=True, cwd=out)


def main():
    global TPS
    p = argparse.ArgumentParser()
    p.add_argument("--zig", default="zig")
    p.add_argument("--out", required=True, type=pathlib.Path)
    p.add_argument("--iterations", type=int, default=15)
    p.add_argument("--tps", type=float, default=500)
    p.add_argument("--build-only", action="store_true")
    p.add_argument("--skip-build", action="store_true")
    args = p.parse_args()
    TPS = args.tps
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    binary = out / "agent_bench"
    if not args.skip_build:
        zig(args, out, "test", *zig_modules(HERE / "engine.zig", "provider-utils"))
        zig(args, out, "build-exe", "-OReleaseSafe", f"-femit-bin={binary}",
            *zig_modules(HERE / "agent_bench.zig", "provider", "provider-utils", "openai-compatible", "groq"))
    if args.build_only:
        return

    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    env = {k: v for k, v in os.environ.items() if "proxy" not in k.lower()}

    def run(mode, scenario, n, connect=0):
        with LOCK:
            STATS.update(connections=0, requests=0)
        url = f"http://127.0.0.1:{server.server_address[1]}/c{connect}/openai/v1"
        done = subprocess.run([str(binary), mode, url, scenario, str(n)],
                              capture_output=True, text=True, timeout=300, env=env)
        if done.returncode:
            raise SystemExit(f"{mode}/{scenario} exited {done.returncode}: {done.stderr[-2000:]}")
        with LOCK:
            return [json.loads(line) for line in done.stdout.splitlines()], dict(STATS)

    failures, report = [], []

    def check(ok, what):
        print("ok  " if ok else "FAIL", what)
        if not ok:
            failures.append(what)

    print("== correctness and negative controls")
    rows, stats = run("groq", "parallel", 1)
    print("info shipped groq:", rows[0]["err"], repr(rows[0]["text"]), stats)
    check(stats["requests"] == 0 and rows[0]["err"] is None and rows[0]["text"] == "",
          "shipped groq reports an empty success without sending a request")
    for scenario in ("text", "parallel", "whole", "burst", "fragments", "chain", "side_effect_ok", "stale"):
        for mode in ("compat", "base", "engine"):
            rows, stats = run(mode, scenario, 1)
            check(rows[0]["err"] is None and rows[0]["text"] == expected(scenario),
                  f"{mode} {scenario}: answer reflects every tool result {stats} {rows[0]['err'] or ''}")
            if scenario == "stale" and mode == "engine":
                check(rows[0]["stale_retries"] == 1 and rows[0]["reads"] == 1, "engine stale: one retry, tool ran once")
            if scenario == "side_effect_ok":
                check(rows[0]["writes"] == 1, f"{mode} side_effect_ok: committed exactly once")
    for scenario, error in (("err_mid", "ProviderStreamError"), ("truncated", None),
                            ("length", "OutputTruncated"), ("side_effect_error", "ProviderStreamError"),
                            ("bad_args", "InvalidToolArguments"), ("http_429", "ApiStatus")):
        for mode in ("base", "engine"):
            rows, _ = run(mode, scenario, 1)
            r = rows[0]
            check(r["err"] is not None and error in (None, r["err"]) and r["text"] == "" and r["writes"] == 0,
                  f"{mode} {scenario}: {r['err']}, no write (speculative reads run: {r['reads']})")

    print(f"== latency, n={args.iterations}, {args.tps:g} tokens/s, median [p10-p90] ms")
    for connect in (0, 40):
        for scenario in ("text", "parallel", "slow_first", "slow_last", "whole", "burst", "mixed", "chain"):
            samples = {m: [] for m in ("compat", "base", "warm", "early", "engine")}
            conns = {}
            # Interleave modes so that machine noise hits all of them.
            for i in range(args.iterations):
                if scenario == "mixed":
                    SCENARIOS["mixed"] = reads(*mixed_latencies(i))
                for mode in samples:
                    rows, stats = run(mode, scenario, 1, connect)
                    if rows[0]["text"] != expected(scenario):
                        raise SystemExit(f"wrong answer: {rows[0]}")
                    samples[mode].append(rows[0])
                    conns[mode] = stats["connections"]
            for mode, rs in samples.items():
                def q(field):
                    v = sorted(r[field] / 1e6 for r in rs if r[field] is not None)
                    return (statistics.median(v), v[len(v) // 10], v[-1 - len(v) // 10]) if v else None
                wall, first = q("wall_ns"), q("first_text_ns")
                entry = {"connect_ms": connect, "scenario": scenario, "mode": mode, "wall": wall,
                         "first_text": first, "connections": conns[mode], "decode": q("decode_ns")}
                report.append(entry)
                print(f"setup={connect:2} {scenario:10} {mode:7} wall {wall[0]:7.1f} [{wall[1]:.1f}-{wall[2]:.1f}]"
                      f"  first text {first[0] if first else float('nan'):7.1f}  conns {conns[mode]}"
                      f"  decode {entry['decode'][0]:.2f}")
            saved = sorted((b["wall_ns"] - e["wall_ns"]) / 1e6 for b, e in zip(samples["base"], samples["engine"]))
            print(f"setup={connect:2} {scenario:10} engine saves (paired) median {statistics.median(saved):.1f} ms,"
                  f" min {saved[0]:.1f}, max {saved[-1]:.1f}")
            report.append({"connect_ms": connect, "scenario": scenario, "paired_saving_ms": saved})
    (out / "results.json").write_text(json.dumps(report, indent=1))
    if failures:
        raise SystemExit(f"{len(failures)} check(s) failed")


if __name__ == "__main__":
    main()
