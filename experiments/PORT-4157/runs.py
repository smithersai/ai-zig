"""Runs every transcription design against the same audio and faults, then scores it.

    python3 runs.py BENCH_BINARY OUTPUT_DIR [--reps N] [--only SCENARIO,...]

Correctness is a word-level edit alignment of the final transcript against the
script. Caption latency is measured per word, from the moment the word was fully
spoken until it was first shown correctly (`shown`) and first shown as final.
"""
import argparse, array, json, math, os, pathlib, random, ssl, subprocess, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor
from mock_deepgram import RATE, WORDS, cycles

HERE = pathlib.Path(__file__).resolve().parent
ROLL = lambda ms: ["rolling", "--interval", str(ms)]
ALL = {"original": ["original"], "batch": ["batch"], "rolling-4000": ROLL(4000), "rolling-1000": ROLL(1000), "rolling-250": ROLL(250),
       "live": ["live"], "naive-live": ["naive"]}
LIVE = {"live": ["live"], "naive-live": ["naive"]}
MUTE = ["mute", "12"]  # expanded per speech: the caller mutes in the first pause after 8 s
SCENARIOS = {
    "clean": (ALL, [], []),
    "slow-interims": (LIVE, ["--emit", "1.0"], []),
    "drop": (ALL, ["--fault", "drop@7.15"], []),
    "drop-x4": (ALL, ["--fault", "drop@3.1", "--fault", "drop@7.15", "--fault", "drop@11.2", "--fault", "drop@15.3"], []),
    "outage-3s": (ALL, ["--fault", "outage@7.15+3"], []),
    "stall": (ALL, ["--fault", "stall@7.15"], []),
    "mute-12s": (LIVE, [], MUTE),
    "rtt-300ms": (ALL, ["--one-way", "0.15"], []),
    # Controls: these must NOT come back as a complete transcript.
    "bad-key": ({"live": ["live"]}, [], ["--key", "wrong"]),
    "buffer-2s-outage-5s": ({"live": ["live"]}, ["--fault", "outage@7.15+5"], ["--buffer_s", "2"]),
    "dead-server": ({"live": ["live"]}, ["--fault", "outage@7.15+999"], ["--give_up_ms", "4000"]),
}


def speech(seed, seconds):
    rng, frames, truth = random.Random(seed), [None] * 10, []
    while len(frames) < seconds * 50 - 60:
        for _ in range(rng.randint(5, 9)):
            index = rng.randrange(len(WORDS))
            truth.append((WORDS[index], len(frames) / 50, len(frames) / 50 + 0.3))
            frames += [index] * 15 + [None] * rng.randint(3, 6)
        frames += [None] * rng.randint(20, 35)
    pcm = array.array("h")
    for f in frames:
        pcm.extend([0] * 320 if f is None else [int(8000 * math.sin(2 * math.pi * cycles(f) * (i + 0.5) / 320)) for i in range(320)])
    return pcm.tobytes(), truth


def align(want, got):
    """Returns (missing, extra, wrong) of a minimal edit alignment."""
    row = [(j, 0, j, 0) for j in range(len(got) + 1)]
    for i, w in enumerate(want, 1):
        new = [(i, i, 0, 0)]
        for j, g in enumerate(got, 1):
            a, b, c = row[j - 1], row[j], new[j - 1]
            new.append(min((a[0] + (w != g), a[1], a[2], a[3] + (w != g)), (b[0] + 1, b[1] + 1, b[2], b[3]), (c[0] + 1, c[1], c[2] + 1, c[3])))
        row = new
    return row[-1][1:]


def pct(values, q):
    values = sorted(values)
    return round(values[min(len(values) - 1, int(q * len(values)))], 3) if values else None


def score(events, truth, stats, seconds, mute):
    result = next((e for e in events if e["kind"] == "result"), {"words": [], "t": None, "note": ""})
    got = [w["text"] for w in result["words"]]
    missing, extra, wrong = align([w for w, _, _ in truth], got)
    spoken = lambda end: end + (mute[1] if mute and end > mute[0] else 0)
    shown, final = [], []
    for text, start, end in truth:
        def first(kinds):
            for e in events:
                if e["kind"] in kinds and any(w["text"] == text and abs(w["start"] - start) < 0.1 for w in e["words"]):
                    return e["t"] - spoken(end)
        for out, kinds in ((shown, ("interim", "final")), (final, ("final",))):
            t = first(kinds)
            if t is not None:
                out.append(t)
    drift = max((min((abs(w["start"] - s) for t, s, _ in truth if t == w["text"]), default=9) for w in result["words"]), default=None)
    return {"words": len(truth), "got": len(got), "missing": missing, "extra": extra, "wrong": wrong,
            "never_shown": len(truth) - len(shown), "shown_p50": pct(shown, .5), "shown_p95": pct(shown, .95), "shown_max": pct(shown, 1),
            "final_p50": pct(final, .5), "final_p95": pct(final, .95),
            "done_after_speech": round(result["t"] - spoken(seconds), 2) if result["t"] else None,
            "timestamp_error": round(drift, 3) if drift is not None else None,
            "billed_x": round(stats["billed_seconds"] / seconds, 2), "requests": stats["requests"],
            "note": result["note"], "gaps": [e["note"] for e in events if e["kind"] == "gap"],
            "failed": [e["note"] for e in events if e["kind"] == "failed"],
            "server": {k: stats[k] for k in ("violations", "idle_closes", "keepalives", "refused", "max_catchup_rate")}}


def run(bench, out, seed, scenario, name, tls=None):
    _, server_args, client_args = SCENARIOS[scenario]
    variant = SCENARIOS[scenario][0][name]
    pcm, truth = speech(seed, 20)
    mute = None
    if client_args is MUTE:
        at = next(a[2] for a, b in zip(truth, truth[1:]) if a[2] >= 8 and b[1] - a[2] >= 0.4) + 0.2
        mute = (at, float(MUTE[1]))
        client_args = ["--mute_at_ms", str(round(at * 1000)), "--mute_ms", str(round(mute[1] * 1000))]
    path = out / f"speech-{seed}.raw"
    if not path.exists() or path.stat().st_size != len(pcm):
        path.write_bytes(pcm)
    extra = ["--tls-cert", tls[0], "--tls-key", tls[1]] if tls else []
    mock = subprocess.Popen([sys.executable, str(HERE / "mock_deepgram.py"), "--port", "0", *server_args, *extra], stdout=subprocess.PIPE, text=True)
    try:
        port = mock.stdout.readline().split()[1]
        scheme, context = ("https", ssl.create_default_context(cafile=tls[0])) if tls else ("http", None)
        # An empty proxy map keeps loopback traffic on loopback.
        get = lambda p: json.load(urllib.request.build_opener(urllib.request.ProxyHandler({}), *([urllib.request.HTTPSHandler(context=context)] if tls else [])).open(f"{scheme}://localhost:{port}{p}"))
        get("/__start")
        done = subprocess.run([bench, "--variant", *variant, "--base", f"{scheme}://localhost:{port}", "--audio", str(path), *client_args,
                               *(["--ca", tls[0]] if tls else [])], capture_output=True, text=True, timeout=120)
        stats = {}
        if done.returncode:
            raise SystemExit(f"{scenario}/{name} exited {done.returncode}: {done.stderr[-2000:]}")
        for _ in range(3):
            try:
                stats = get("/__stats")
                break
            except OSError:
                pass  # the server is in a simulated outage
    finally:
        mock.terminate()
        mock.wait()
    stats = stats or {"billed_seconds": float("nan"), "requests": None, "violations": [], "idle_closes": 0, "keepalives": 0, "refused": None, "max_catchup_rate": 0}
    events = [json.loads(line) for line in done.stdout.splitlines()]
    return {"scenario": scenario, "variant": name, "seed": seed, "tls": bool(tls), **score(events, truth, stats, len(pcm) / 2 / RATE, mute)}


def self_test():
    """The scorer must notice each kind of damage."""
    assert align("a b c d".split(), "a b c d".split()) == (0, 0, 0)
    assert align("a b c d".split(), "a c d".split()) == (1, 0, 0)
    assert align("a b c d".split(), "a b b c d".split()) == (0, 1, 0)
    assert align("a b c d".split(), "a [cut] c d".split()) == (0, 0, 1)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("bench")
    p.add_argument("out", type=pathlib.Path)
    p.add_argument("--reps", type=int, default=3)
    p.add_argument("--only")
    p.add_argument("--tls", action="store_true", help="live only, over TLS with a throwaway local certificate")
    a = p.parse_args()
    self_test()
    a.out.mkdir(parents=True, exist_ok=True)
    tls = None
    if a.tls:
        tls = (str(a.out / "cert.pem"), str(a.out / "key.pem"))
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2", "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=DNS:localhost", "-keyout", tls[1], "-out", tls[0]], check=True, capture_output=True)
    for scenario in a.only.split(",") if a.only else SCENARIOS:
        names = ["live"] if a.tls else list(SCENARIOS[scenario][0])
        jobs = [(seed, n) for seed in range(1, a.reps + 1) for n in names]
        for seed, _ in jobs[::len(names)]:
            (a.out / f"speech-{seed}.raw").write_bytes(speech(seed, 20)[0])
        with ThreadPoolExecutor(len(names)) as pool:  # paced by the wall clock, so nearly idle
            rows = list(pool.map(lambda j: run(a.bench, a.out, j[0], scenario, j[1], tls), jobs))
        with open(a.out / "results.jsonl", "a") as f:
            for r in rows:
                f.write(json.dumps(r) + "\n")
        for n in names:
            rs = [r for r in rows if r["variant"] == n]
            total = lambda k: sum(r[k] for r in rs)
            worst = lambda k: max((r[k] for r in rs if r[k] is not None), default=None)
            print(f"{scenario:20} {n:13} words {total('got'):3}/{total('words'):3} missing {total('missing'):3} extra {total('extra'):2} wrong {total('wrong'):2} "
                  f"| shown p50 {worst('shown_p50')} p95 {worst('shown_p95')} max {worst('shown_max')} | final p50 {worst('final_p50')} p95 {worst('final_p95')} "
                  f"| done {worst('done_after_speech')} | billed x{worst('billed_x')} | {rs[0]['note'] or rs[0]['failed']} {rs[0]['gaps'] or ''} "
                  f"{[r['server'] for r in rs if r['server']['violations'] or r['server']['idle_closes']] or ''}", flush=True)


if __name__ == "__main__":
    main()
