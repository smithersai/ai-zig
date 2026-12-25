"""Checks and measurements for PORT-4159.

  python3 check.py <client> test            correctness and negative controls
  python3 check.py <client> bench [seeds]   paired comparison under cuts
  python3 check.py <client> demo            watch one cut reply heal
"""
import concurrent.futures
import json
import pathlib
import signal
import statistics
import subprocess
import sys
import tempfile
import time

from replay_server import Replay

CLIENT = sys.argv[1]
SERVER = Replay()
POLICIES = ("compat", "none", "restart", "continue_prefix")
counter = iter(range(10**9))


def run(policy, args=(), timeout=300, **settings):
    settings = {"id": f"run{next(counter)}", **settings}
    done = subprocess.run([CLIENT, SERVER.url(**settings), policy, "--quiet", *args],
                          capture_output=True, text=True, timeout=timeout)
    result = json.loads(done.stderr.strip().splitlines()[-1])
    result["server"] = SERVER.stats[settings["id"]]
    want = SERVER.recording(settings.get("fix", "text")).reply()
    result["exact"] = result["error"] is None and all(result[k] == want[k] for k in want)
    return result


def test():
    failures = 0

    def check(name, ok, detail=""):
        nonlocal failures
        failures += not ok
        print(("ok    " if ok else "FAIL  ") + name + (f"  {detail}" if detail or not ok else ""))

    size = {f: len(SERVER.recording(f).events) for f in ("text", "reasoning", "tool-call")}
    for fix in size:
        r = run("continue_prefix", fix=fix)
        check(f"uncut {fix} is exact in one request", r["exact"] and r["server"]["requests"] == 1)
        r = run("none", fix=fix, cuts="10")
        check(f"control: cut {fix} without repair is reported as an error", r["error"] == "StreamInterrupted" and not r["exact"])

    for fix, n in size.items():
        with concurrent.futures.ThreadPoolExecutor(12) as pool:
            rows = list(pool.map(lambda c: run("continue_prefix", fix=fix, cuts=c), range(n)))
        good = [r["exact"] and r["withdrawn_bytes"] == 0 for r in rows]
        check(f"{fix} is exact after a cut at every token", all(good), f"{sum(good)}/{n}")
    r = run("continue_prefix", fix="reasoning", cuts="30-40-50-60")
    check("four cuts in one reply", r["exact"] and r["attempts"] == 5 and r["server"]["generated"] == size["reasoning"])
    for how in ("eof", "mid", "busy"):
        r = run("continue_prefix", cuts="100", how=how)
        check(f"cut by {how}", r["exact"] and r["attempts"] == 2)
    r = run("continue_prefix", status="503-429")
    check("503 then 429 before any output", r["exact"] and r["attempts"] == 3)
    r = run("continue_prefix", cuts="150", args=("--max-tokens", "200"))
    check("max_tokens covers the whole reply", r["finish"] == "length" and r["output_tokens"] == 200
          and r["server"]["max_tokens"] == [200, 50] and r["server"]["generated"] == 200, r["server"]["max_tokens"])

    r = run("continue_prefix", status="401")
    check("control: 401 is not retried", r["error"] == "RequestRejected" and r["server"]["requests"] == 1)
    r = run("continue_prefix", cuts="100", how="garbage")
    check("control: malformed event is an error, not a cut", r["error"] == "InvalidStreamEvent" and r["server"]["requests"] == 1)
    r = run("continue_prefix", cuts="10-10-10-10-10")
    check("control: gives up after five attempts", r["error"] == "StreamInterrupted" and r["server"]["requests"] == 5)
    for fix in ("text", "reasoning"):
        r = run("continue_prefix", fix=fix, cuts="100", mode="ignore_prefix")
        check(f"control: {fix} server that ignores the prefix is caught", r["error"] == "PrefixIgnored")
    want = SERVER.recording("text").reply()["text"]
    r = run("continue_prefix", cuts="3", mode="ignore_prefix")
    check("KNOWN GAP: a prefix under 32 bytes cannot be checked, so text repeats",
          r["error"] is None and r["text"] != want, f"{len(r['text']) - len(want)} extra bytes")

    with tempfile.TemporaryDirectory() as tmp:
        journal = pathlib.Path(tmp, "journal")
        url = SERVER.url(id="crash", fix="text", tok=5)
        command = [CLIENT, url, "continue_prefix", "--quiet", "--journal", str(journal)]
        for _ in range(3):
            process = subprocess.Popen(command, stderr=subprocess.DEVNULL)
            time.sleep(0.5)
            process.send_signal(signal.SIGKILL)
            process.wait()
        done = subprocess.run(command, capture_output=True, text=True)
        r = json.loads(done.stderr.strip().splitlines()[-1])
        requests = SERVER.stats["crash"]["requests"]
        check("reply survives three SIGKILLs", r["text"] == want and requests == 4, f"{requests} requests")

    try:
        run("continue_prefix", cuts="100", how="stall", timeout=5)
        check("KNOWN GAP: silent stall", False, "expected a hang")
    except subprocess.TimeoutExpired:
        check("KNOWN GAP: a silent stall is not repaired, because StdHttpClient has no timeout", True)
    print(f"{failures} failures")
    return failures


def bench(seeds):
    print("TTFT 400 ms, 20 ms/token (assumed); long4000 uses 4 ms/token. Same cut schedule for each arm; 5 attempts.")
    print(f"{'reply':10} {'hazard':>8} {'arm':16} {'exact':>7} {'p50 s':>7} {'p90 s':>7} {'first s':>8} {'tokens':>8} {'withdrawn':>10}")
    plan = [("text", 0), ("text", 1 / 800), ("text", 1 / 400), ("text", 1 / 150),
            ("reasoning", 1 / 200), ("tool-call", 1 / 40), ("long4000", 1 / 2000)]
    for fix, hazard in plan:
        pace = 4 if fix.startswith("long") else 20
        jobs = [(p, s) for s in range(seeds) for p in POLICIES]
        with concurrent.futures.ThreadPoolExecutor(20) as pool:
            rows = list(pool.map(lambda j: run(j[0], fix=fix, hazard=hazard, seed=j[1], ttft=400, tok=pace), jobs))
        for policy in POLICIES:
            mine = [r for (p, _), r in zip(jobs, rows) if p == policy]
            good = sorted(r["ms"] / 1000 for r in mine if r["exact"])
            first = [r["first_ms"] / 1000 for r in mine if r["first_ms"]]
            p50 = f"{statistics.median(good):.2f}" if good else "-"
            p90 = f"{good[min(len(good) - 1, int(len(good) * 0.9))]:.2f}" if good else "-"
            head = f"{statistics.median(first):.2f}" if first else "-"
            rate = f"1/{round(1 / hazard)}" if hazard else "0"
            print(f"{fix:10} {rate:>8} {policy:16} {len(good):>3}/{len(mine):<3} {p50:>7} {p90:>7} {head:>8} "
                  f"{statistics.mean(r['server']['generated'] for r in mine):>8.0f} "
                  f"{statistics.mean(r['withdrawn_bytes'] for r in mine):>8.0f} B", flush=True)


def demo():
    for policy in ("restart", "continue_prefix"):
        print(f"\n===== {policy}: connection lost after 60 and then 50 more tokens =====", flush=True)
        subprocess.run([CLIENT, SERVER.url(id=f"demo-{policy}", fix="reasoning", cuts="60-50", tok=5), policy],
                       stderr=subprocess.DEVNULL)
        print(f"\n[server generated {SERVER.stats[f'demo-{policy}']['generated']} tokens]", flush=True)


if sys.argv[2] == "test":
    sys.exit(bool(test()))
elif sys.argv[2] == "bench":
    bench(int(sys.argv[3]) if len(sys.argv) > 3 else 40)
else:
    demo()
