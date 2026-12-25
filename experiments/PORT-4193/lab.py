#!/usr/bin/env python3
"""Local fixture server and scorer for the PORT-4193 side-by-side experiment.

  python3 lab.py <pplx-lab binary> [all|accuracy|latency|adverse|cpu]

The server speaks both wire formats from one synthetic answer set: legacy
/chat/completions and the Agent API's /v1/agent event stream. No network
beyond 127.0.0.1 is used. All facts, names and keys are invented.
"""
import gzip, http.server, json, math, os, pathlib, statistics, subprocess, sys, threading, time

HERE = pathlib.Path(__file__).resolve().parent
KEY = "synthetic-key"
SETS = {n: json.loads((HERE / "fixtures" / f"{n}.json").read_text()) for n in ("dev", "holdout")}
ANSWERS = {a["id"]: a for s in SETS.values() for a in s}
SEARCH_S, TOKEN_S = 0.300, 0.015  # pacing of the `paced` scenario


def answer_text(a):
    return " ".join(text for _, text in a["claims"])


def results(a, scenario):
    out = [dict(id=i, title=t, url=f"https://example.invalid/{a['id']}/{i}", snippet=s, date=None, source="web") for i, t, s in a["sources"]]
    if scenario == "foreign":  # negative control: evidence from an unrelated answer
        ids = list(ANSWERS)
        other = ANSWERS[ids[(ids.index(a["id"]) + 1) % len(ids)]]
        for r, (_, t, s) in zip(out, other["sources"]):
            r.update(title=t, snippet=s)
    if scenario == "nosnippet":
        for r in out:
            r["snippet"] = ""
    if scenario == "bigsource":
        for r in out:
            r["snippet"] += " Unrelated filler about gardens and weather." * 6000
    return out


def events(a, scenario):
    text, found = answer_text(a), results(a, scenario)
    words = text.split(" ")
    deltas = [w if i == 0 else " " + w for i, w in enumerate(words)]
    seq = 0

    def ev(kind, **kw):
        nonlocal seq
        seq += 1
        return dict(type=kind, sequence_number=seq, **kw)

    base = dict(id="resp_1", object="response", created_at=1, model="fixture/model")
    yield ev("response.created", response=dict(base, status="in_progress", output=[]))
    yield ev("response.reasoning.started")
    if scenario != "late":
        yield ev("response.reasoning.search_results", results=found)
    if scenario == "newevent":
        yield ev("response.future.thing", payload={"x": [1, 2]}, results_v2="?")
    yield ev("response.reasoning.stopped")
    cut = len(deltas) // 2 if scenario in ("truncated", "failed", "malformed", "lostdeltas") else len(deltas)
    for d in deltas[:cut]:
        yield ev("response.output_text.delta", item_id="msg_1", output_index=1, content_index=0, delta=d)
    if scenario == "truncated":
        return
    if scenario == "failed":
        yield ev("response.failed", error=dict(message="upstream model overloaded", code="overloaded"))
        return
    if scenario == "malformed":
        yield "{not json"
        return
    output = [dict(type="search_results", queries=[a["q"]], results=found),
              dict(type="message", id="msg_1", role="assistant", status="completed", content=[dict(type="output_text", text=text, annotations=[])])]
    yield ev("response.output_item.done", output_index=1, item=output[1])
    yield ev("response.completed", response=dict(base, status="completed", output=output, usage=dict(input_tokens=10, output_tokens=len(words), total_tokens=10 + len(words))))


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, status, body, ctype="application/json", encoding=None):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        if encoding:
            self.send_header("Content-Encoding", encoding)
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_POST(self):
        try:
            self.answer()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def answer(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        _, scenario, path = self.path.split("/", 2)
        if self.headers.get("Authorization") != f"Bearer {KEY}":
            return self.reply(401, b'{"error":{"message":"Invalid API key"}}')
        if path == "chat/completions":
            if scenario == "sunset":
                return self.reply(410, b'{"error":{"message":"Chat Completions has been shut down"}}')
            a = ANSWERS[body["messages"][-1]["content"]]
            text = answer_text(a)
            if scenario == "paced":
                time.sleep(SEARCH_S + TOKEN_S * len(text.split(" ")))
            found = results(a, scenario)
            for r in found:
                r.pop("id")
            return self.reply(200, json.dumps(dict(id="c1", model="sonar-pro", object="chat.completion", created=1,
                citations=[r["url"] for r in found], search_results=found,
                choices=[dict(index=0, finish_reason="stop", message=dict(role="assistant", content=text))],
                usage=dict(prompt_tokens=10, completion_tokens=20, total_tokens=30))).encode())
        assert path == "v1/agent" and body["preset"] == "low" and body["stream"] is True
        a = ANSWERS[body["input"][-1]["content"]]
        nl = "\r\n" if scenario == "crlf" else "\n"
        frames = []
        for e in events(a, scenario):
            data = e if isinstance(e, str) else json.dumps(e, ensure_ascii=False)
            kind = "message" if isinstance(e, str) else e["type"]
            frames.append((kind, f"event: {kind}{nl}data: {data}{nl}{nl}".encode()))
        if scenario == "gzip" and "gzip" in self.headers.get("Accept-Encoding", ""):
            return self.reply(200, gzip.compress(b"".join(f for _, f in frames)), "text/event-stream", "gzip")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()
        for kind, f in frames:
            if scenario == "paced":
                time.sleep(SEARCH_S if kind.endswith("search_results") else TOKEN_S if kind.endswith("delta") else 0)
            step = 3 if scenario == "tinychunks" else len(f)
            for i in range(0, len(f), step):
                part = f[i:i + step]
                self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
                self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")
        self.close_connection = True


class Lab:
    def __init__(self, binary):
        self.binary = binary
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def run(self, mode, scenario, question, setting_key=True, env_key=False):
        env = {k: v for k, v in os.environ.items() if k != "PERPLEXITY_API_KEY"}
        if env_key:
            env["PERPLEXITY_API_KEY"] = KEY
        cmd = [self.binary, mode, f"http://127.0.0.1:{self.server.server_port}/{scenario}", question] + ([KEY] if setting_key else [])
        p = subprocess.run(cmd, capture_output=True, env=env, timeout=60)
        if p.returncode:
            raise RuntimeError(f"{cmd} exited {p.returncode}: {p.stderr[-2000:].decode()}")
        return p.stdout.decode() if mode == "demo" else [json.loads(x) for x in p.stdout.splitlines()]


def text_of(ev):
    return "".join(e["v"] for e in ev if e["k"] == "text")


def wilson(k, n):
    if n == 0:
        return "n/a"
    z, p = 1.96, k / n
    c, h = p + z * z / (2 * n), z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return f"{k}/{n} = {100 * p:.0f}% (95% CI {100 * (c - h) / (1 + z * z / n):.0f}-{100 * (c + h) / (1 + z * z / n):.0f}%)"


def judge(lab, mode, answers, scenario="normal", show=False):
    """What a reader is told about each labelled claim."""
    bad = bad_warned = good = good_warned = explained = 0
    kinds = {}
    for a in answers:
        ev = lab.run(mode, scenario, a["id"], env_key=mode == "original")
        full = answer_text(a)
        assert text_of(ev) == full, (mode, a["id"], ev[-1])
        ids = {str(e["v"]["id"]) for e in ev if e["k"] == "source"}
        verdicts = {e["v"]["start"]: e["v"] for e in ev if e["k"] == "claim"}
        at = 0
        for label, claim in a["claims"]:
            v = verdicts.get(len(full[:at].encode()))
            if mode in ("evidence", "overlap"):
                assert v, ("claim without verdict", a["id"], claim)
                warned = v["warn"]
                explained += warned and bool(v["quote"])
            else:
                # Credit designs that deliver sources: a marker without a
                # matching source is something an application could show.
                marker = claim[claim.rindex("[") + 1:-1]
                warned = bool(ids) and marker not in ids
            if label == "ok":
                good, good_warned = good + 1, good_warned + warned
            else:
                bad, bad_warned = bad + 1, bad_warned + warned
                k = kinds.setdefault(label, [0, 0])
                k[0] += warned
                k[1] += 1
            if show and warned == (label == "ok"):
                print(f"    miss  {label:10} {v['verdict'] if v else '-':13} {claim}")
            at += len(claim) + 1
    return dict(bad=(bad_warned, bad), good=(good_warned, good), kinds=kinds, explained=explained)


def accuracy(lab, sets=("dev", "holdout")):
    for name in sets:
        print(f"\n## Wrong citations: {name} set")
        for mode in ("original", "stack", "overlap", "evidence"):
            r = judge(lab, mode, SETS[name], show=mode == "evidence")
            print(f"{mode:9} bad claims the reader is warned about {wilson(*r['bad'])}; correct claims wrongly flagged {wilson(*r['good'])}")
            if mode in ("overlap", "evidence"):
                print("          by kind", {k: f"{x}/{y}" for k, (x, y) in r["kinds"].items()}, f"warnings with a quote: {r['explained']}")
    print("\n## Negative controls (evidence design)")
    every = SETS["dev"] + SETS["holdout"]
    r = judge(lab, "evidence", every, "foreign")
    print(f"sources replaced by unrelated ones: claims still marked supported {r['good'][1] - r['good'][0] + r['bad'][1] - r['bad'][0]}/{r['good'][1] + r['bad'][1]} (want 0)")
    r = judge(lab, "evidence", every, "nosnippet")
    print(f"sources without text: claims marked supported {r['good'][1] - r['good'][0] + r['bad'][1] - r['bad'][0]}/{r['good'][1] + r['bad'][1]} (want 0)")


def first(ev, kind):
    return next((e["us"] / 1000 for e in ev if e["k"] == kind), None)


def latency(lab, runs=7):
    print(f"\n## Time to reader, synthetic pacing: search {SEARCH_S * 1000:.0f} ms, {TOKEN_S * 1000:.0f} ms per word, {runs} runs, median ms")
    for mode in ("original", "stack", "evidence"):
        got = [lab.run(mode, "paced", "h5", env_key=mode == "original") for _ in range(runs)]
        cols = {}
        for label, pick in (("first source", lambda e: first(e, "source")), ("first text", lambda e: first(e, "text")),
                            ("first verdict", lambda e: first(e, "claim")), ("done", lambda e: first(e, "end"))):
            vals = [pick(e) for e in got]
            cols[label] = "never" if None in vals else f"{statistics.median(vals):.0f} [{min(vals):.0f}-{max(vals):.0f}]"
        print(f"{mode:9}", cols)
    lag = []
    for ev in got:
        text_at, n = [], 0
        for e in ev:
            if e["k"] == "text":
                n += len(e["v"].encode())
                text_at.append((n, e["us"]))
            elif e["k"] == "claim":
                shown = next(us for n_, us in text_at if n_ >= e["v"]["end"])
                lag.append((e["us"] - shown) / 1000)
    print(f"evidence  verdict after its sentence was fully shown: median {statistics.median(lag):.1f} ms, worst {max(lag):.1f} ms (n={len(lag)}; about one word of look-ahead)")


def outcome(ev, full):
    text, last = text_of(ev), ev[-1] if ev else dict(k="nothing", v=None)
    claims = [e for e in ev if e["k"] == "claim"]
    state = "whole answer" if text == full else f"{len(text)}/{len(full)} chars" if text else "no text"
    if last["k"] == "error":
        return f"{state}, error {last['v']['name']}: {last['v']['message']}"
    return f"{state}, ended {last['v']!r}, {len({e['v']['id'] for e in ev if e['k'] == 'source'})} sources" + (f", {len(claims)} verdicts" if claims else "")


def adverse(lab):
    print("\n## Adverse conditions, what the application receives")
    full = answer_text(ANSWERS["h1"])
    rows = [("key given in settings", "normal", dict(setting_key=True, env_key=False)), ("key in environment", "normal", dict(setting_key=False, env_key=True)),
            ("no key", "normal", dict(setting_key=False)), ("chat endpoint shut down", "sunset", dict(env_key=True))]
    rows += [(n, s, dict(env_key=True)) for n, s in (("3-byte network chunks", "tinychunks"), ("CRLF events", "crlf"), ("unknown event type", "newevent"),
             ("sources only at the end", "late"), ("half the deltas lost", "lostdeltas"), ("sources without text", "nosnippet"), ("260 KB per source", "bigsource"),
             ("connection ends mid-answer", "truncated"), ("provider fails mid-answer", "failed"), ("malformed event", "malformed"), ("gzip-encoded reply", "gzip"))]
    reference = None
    for label, scenario, kw in rows:
        print(label)
        for mode in ("original", "stack", "evidence"):
            if mode == "original" and scenario not in ("normal", "sunset", "nosnippet", "bigsource"):
                continue  # these faults exist only in an event stream
            ev = lab.run(mode, scenario, "h1", **kw)
            print(f"  {mode:9} {outcome(ev, full)}")
            if mode == "evidence":
                verdicts = [e["v"] for e in ev if e["k"] == "claim"]
                verdicts.sort(key=lambda v: v["start"])
                if label == "key given in settings":
                    reference = verdicts
                if scenario in ("tinychunks", "crlf", "newevent", "late", "lostdeltas", "sunset"):
                    assert verdicts == reference, f"{label}: verdicts changed"
                if scenario in ("truncated", "failed", "malformed"):
                    assert ev[-1]["k"] == "error" and verdicts == reference[:len(verdicts)], label


def cpu(lab):
    print("\n## Local cost of checking (20 sources of 3 KB, 4-byte deltas)")
    for n in ("50", "500", "2000"):
        rows = [json.loads(subprocess.run([lab.binary, "cpu", n], capture_output=True, check=True).stdout) for _ in range(5)]
        rows.sort(key=lambda r: r["us_per_claim"])
        print(f"  {n:>5} claims: median run {rows[2]}")


if __name__ == "__main__":
    lab = Lab(str(pathlib.Path(sys.argv[1]).resolve()))
    what = sys.argv[2] if len(sys.argv) > 2 else "all"
    if what == "dev":
        accuracy(lab, ("dev",))
    if what in ("all", "accuracy"):
        accuracy(lab)
    if what in ("all", "adverse"):
        adverse(lab)
    if what in ("all", "latency"):
        latency(lab)
    if what in ("all", "cpu"):
        cpu(lab)
    if what == "demo":
        print(lab.run("demo", "paced", sys.argv[3] if len(sys.argv) > 3 else "h1"))
