#!/usr/bin/env python3
"""Runs every design on identical jobs and faults and scores what the user gets.

    python3 bench.py [path/to/port4197] [scenario ...]

Ground truth comes from the mock's charge log and from the images on disk. Each
image must be a complete PNG whose embedded request matches its job.
"""
import json, os, re, signal, statistics, struct, subprocess, sys, tempfile, time, urllib.request, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "zig-out/bin/port4197")
MODES = ["original", "cautious", "retry", "ledger"]
MODEL = "demo/painter"


def jobs(n, seed=True, prompt="a lighthouse, study {i}", prefix="img"):
    out = []
    for i in range(n):
        inp = {"prompt": prompt.format(i=i)}
        if seed:
            inp["seed"] = 1000 + i
        out.append({"key": f"{prefix}{i:03d}", "model": MODEL, "input": inp})
    return out


def png_request(path):
    """The request embedded in a structurally valid PNG, else None."""
    try:
        data = open(path, "rb").read()
        if data[:8] != b"\x89PNG\r\n\x1a\n":
            return None
        at, found, pixels = 8, None, b""
        while at < len(data):
            size = struct.unpack(">I", data[at:at + 4])[0]
            kind, body = data[at + 4:at + 8], data[at + 8:at + 8 + size]
            if zlib.crc32(kind + body) != struct.unpack(">I", data[at + 8 + size:at + 12 + size])[0]:
                return None
            if kind == b"tEXt":
                found = json.loads(body.split(b"\0", 1)[1])
            if kind == b"IDAT":
                pixels += body
            if kind == b"IEND":
                return found if len(zlib.decompress(pixels)) == 128 * 385 else None
            at += 12 + size
    except (OSError, struct.error, zlib.error, ValueError):
        pass
    return None


class Mock:
    def __init__(self, faults):
        self.p = subprocess.Popen(["node", os.path.join(HERE, "mock/replicate-mock.mjs"), json.dumps(faults)],
                                  stdout=subprocess.PIPE, text=True)
        self.url = f"http://127.0.0.1:{int(self.p.stdout.readline())}"

    def stats(self):
        return json.load(urllib.request.urlopen(self.url + "/_stats"))

    def create(self, inp):
        req = urllib.request.Request(f"{self.url}/v1/models/{MODEL}/predictions", json.dumps({"input": inp}).encode(),
                                     {"authorization": "Bearer test-token", "x-other-user": "1"})
        return json.load(urllib.request.urlopen(req))["id"]

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.p.kill()
        self.p.wait()


def run(mode, url, job_file, out, args=(), kill_after=None):
    """Returns (exit code or None if killed, seconds, stderr, peak RSS in KiB)."""
    env = {"PATH": os.environ["PATH"], "REPLICATE_API_TOKEN": "test-token"}
    with tempfile.TemporaryFile("w+") as err:
        began = time.monotonic()
        p = subprocess.Popen([BIN, mode, url + "/v1", job_file, out, *args], env=env, stderr=err)
        if kill_after is not None:
            while time.monotonic() - began < kill_after and p.poll() is None:
                time.sleep(0.002)
            if p.poll() is None:
                p.send_signal(signal.SIGKILL)
                p.wait()
                return None, time.monotonic() - began, "", 0
            return p.returncode, time.monotonic() - began, "", 0
        limit = time.monotonic() + 120
        rss = 0
        while p.poll() is None:
            if time.monotonic() > limit:
                p.kill()
                p.wait()
                return "hang", 120.0, "", rss
            try:
                for line in open(f"/proc/{p.pid}/status"):
                    if line.startswith("VmHWM"):
                        rss = int(line.split()[1])
            except (OSError, ValueError):
                pass
            time.sleep(0.005)
        seconds = time.monotonic() - began
        err.seek(0)
        return p.returncode, seconds, err.read(), rss


def score(todo, out, stats, foreign=()):
    ids = []
    good = 0
    for job in todo:
        got = png_request(os.path.join(out, job["key"] + "-0.png"))
        if got and got["input"] == job["input"] and got["model"] == job["model"]:
            good += 1
            ids.append(got["id"])
    bought = len(stats["predictions"]) - len(foreign)
    return {"good": good, "bought": bought, "distinct": len(set(ids)), "stolen": len(set(ids) & set(foreign)),
            "requests": stats["http"], "leaks": stats["tokenLeaks"]}


def scenario(name, todo, faults, kills=(), args=(), max_runs=6, modes=MODES, foreign=0, before=None):
    """kills: one SIGKILL time per early run. Then reruns until success, as a user would."""
    rows = {}
    for mode in modes:
        with Mock(faults) as mock, tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            job_file, out = os.path.join(tmp, "jobs.jsonl"), os.path.join(tmp, "out")
            open(job_file, "w").write("".join(json.dumps(j) + "\n" for j in todo))
            others = before(mock) if before else []
            seconds, runs, first = 0.0, 0, None
            for k in kills:
                code, s, _, _ = run(mode, mock.url, job_file, out, args, k)
                seconds, runs = seconds + s, runs + 1
                if code is not None:
                    break
            log, rss = "", 0
            for _ in range(max_runs):
                code, s, log, rss = run(mode, mock.url, job_file, out, args)
                seconds, runs = seconds + s, runs + 1
                if first is None:
                    first = score(todo, out, mock.stats(), others)["good"]
                if code == 0 or mode == "original":
                    break
            r = score(todo, out, mock.stats(), others)
            adopted = re.search(r"adopted=(\d+)", log)
            r.update(adopted=int(adopted[1]) if adopted else 0, first=first, runs=runs, seconds=round(seconds, 2), rss=rss, log=log, n=len(todo))
            rows[mode] = r
            print(f"{name:<22}{mode:<10}images {r['good']:>3}/{len(todo):<4}first-run {first:>3}  charged {r['bought']:>4}"
                  f"  extra {r['bought'] - r['good']:>4}  runs {runs:>2}  {r['seconds']:>6.2f}s  http {r['requests']:>5}"
                  f"  rss {rss // 1024:>3}M  leaks {r['leaks']}"
                  + (f"  adopted {r['adopted']}" if mode == "ledger" else ""), flush=True)
    return rows


FAILS = []


def expect(what, ok):
    print(("PASS " if ok else "MISS ") + what, flush=True)
    if not ok:
        FAILS.append(what)


def exact(rows, n):
    r = rows["ledger"]
    return r["good"] == n and r["bought"] == n and r["distinct"] == n and r["leaks"] == 0


def clean():
    rows = scenario("clean", jobs(48), {})
    expect("clean: ledger delivers 48 images for 48 charges", exact(rows, 48))


def lost():
    rows = scenario("lost response 1/5", jobs(48), {"lose": 5})
    expect("lost: ledger exact in one run", exact(rows, 48) and rows["ledger"]["runs"] == 1)


def stall():
    rows = scenario("stalled response 1/8", jobs(48), {"stall": 8})
    expect("stall: ledger exact in one run", exact(rows, 48) and rows["ledger"]["runs"] == 1)


def errors():
    rows = scenario("mixed errors", jobs(48), {"err_before": 7, "err_after": 6, "err_read": 4, "cut_output": 3, "rate": 20})
    expect("errors: ledger exact in one run", exact(rows, 48) and rows["ledger"]["runs"] == 1)


def kill():
    totals = {}
    for at in (0.02, 0.05, 0.1, 0.2, 0.35, 0.5, 0.7, 0.9, 1.2, 1.5):
        for mode, r in scenario(f"kill at {at}s", jobs(48), {}, kills=[at], modes=["retry", "ledger"]).items():
            t = totals.setdefault(mode, [0, 0, 0, 0])
            t[3] += r["adopted"]; t[0] += r["good"]; t[1] += r["bought"] - 48; t[2] = max(t[2], r["bought"] - 48)
    for mode, t in totals.items():
        print(f"kill sweep total      {mode:<10}images {t[0]}/480  extra charges {t[1]}  worst single run {t[2]}  adopted {t[3]}")
    expect("kill sweep really hit creates whose ID never reached the client", totals["ledger"][3] > 0)
    expect("kill sweep: ledger 480 images, 0 extra charges", totals["ledger"][:2] == [480, 0])


def storm():
    rows = scenario("killed every 0.4s x8", jobs(48), {"lose": 6}, kills=[0.4] * 8, modes=MODES[1:])
    expect("kill storm plus lost responses: ledger exact", exact(rows, 48))


def big():
    rows = scenario("400 images", jobs(400), {}, args=["in_flight=64"], modes=MODES[1:])
    expect("400 images: ledger exact", exact(rows, 400))


def controls():
    rows = scenario("control: bad prompt", jobs(5) + jobs(1, prompt="FAIL {i}", prefix="bad"), {}, max_runs=1, modes=MODES[1:])
    r = rows["ledger"]
    expect("a failed prediction is reported, not hidden or bought again",
           r["good"] == 5 and r["bought"] == 6 and "bad000: NSFW content detected" in r["log"])

    same = jobs(12, seed=False, prompt="four identical requests")
    rows = scenario("control: identical", same, {"lose": 4}, modes=["ledger"])
    expect("12 identical jobs get 12 distinct predictions", exact(rows, 12))

    def others(mock):
        ids = [mock.create(j["input"]) for j in jobs(20)]  # identical, but older than our intent
        time.sleep(3.5)
        ids += [mock.create({"prompt": f"a lighthouse, study {i}", "seed": 1}) for i in range(10)]
        ids += [mock.create({"prompt": "someone else's work", "seed": i}) for i in range(50)]
        return ids
    rows = scenario("control: shared acct", jobs(20), {"lose": 4, "page": 10}, modes=["ledger"], before=others)
    expect("other predictions in the account are never taken", exact(rows, 20) and rows["ledger"]["stolen"] == 0)

    rows = scenario("control: gone output", jobs(4), {"expire": 1}, max_runs=2, modes=["ledger"])
    r = rows["ledger"]
    expect("an expired output is reported and not bought again", r["good"] == 0 and r["bought"] == 4 and "expired" in r["log"])

    with Mock({}) as mock, tempfile.TemporaryDirectory() as tmp:
        job_file, out = os.path.join(tmp, "j"), os.path.join(tmp, "o")
        open(job_file, "w").write(json.dumps(jobs(1)[0]) + "\n")
        run("ledger", mock.url, job_file, out)
        changed = jobs(1)[0]
        changed["input"]["seed"] = 5
        open(job_file, "w").write(json.dumps(changed) + "\n")
        code, _, log, _ = run("ledger", mock.url, job_file, out)
        expect("a reused key with other input is refused before any charge",
               code != 0 and "KeyReused" in log and len(mock.stats()["predictions"]) == 1)

    # Must miss: this proves the harness can see a duplicate and marks the real limit.
    rows = scenario("control: lag > settle", jobs(20), {"lose": 4, "lag_ms": 4000}, modes=["ledger"])
    expect("feed lag beyond the settle window DOES cause extra charges (known limit)", rows["ledger"]["bought"] > 20)


def latency():
    """Clean-path wall time in rotating order, seven rounds."""
    arms = [("retry", ()), ("ledger", ()), ("ledger", ("feed_ms=100",))]
    times = {arm: [] for arm in arms}
    for i in range(7):
        for arm in arms[i % 3:] + arms[:i % 3]:
            for r in scenario(f"latency round {i}", jobs(32), {}, modes=[arm[0]], args=arm[1]).values():
                times[arm].append(r["seconds"])
    for (mode, args), t in times.items():
        print(f"latency 32 images     {mode} {' '.join(args):<14}median {statistics.median(t):.2f}s  range {min(t):.2f}-{max(t):.2f}s")


ALL = dict(clean=clean, lost=lost, stall=stall, errors=errors, kill=kill, storm=storm, big=big, controls=controls, latency=latency)
for pick in sys.argv[2:] or ALL:
    ALL[pick]()
print("ALL EXPECTATIONS MET" if not FAILS else f"{len(FAILS)} MISSED: {FAILS}")
sys.exit(bool(FAILS))
