#!/usr/bin/env python3
"""Compare bulk-embedding designs on one corpus against the loopback mock.

  baseline  ai.embedMany over StdHttpClient: today's design, repaired to run
  dom       the new engine, bodies buffered and decoded with std.json
  stream    the new engine, bodies decoded straight into the matrix

Every result matrix is compared byte for byte with one computed by the mock's
own (Go) number parser. Prints one JSON object per run.

  zig build -Doptimize=ReleaseFast
  go -C mock build -o ../zig-out/bin/mock .
  python3 compare.py --work DIR all        # DIR must be new or from an earlier run
"""
import argparse, json, mmap, multiprocessing, os, random, resource, signal, statistics, struct, subprocess, sys, tempfile, time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
POISON = "[[refuse]]"
WORDS = ("river stone signal lantern copper orbit meadow ledger harbor velvet engine "
         "winter cobalt thread margin beacon na\u00efve \u6771\u4eac \U0001f30a tab\\t \"quoted\"").split()


def check(out, truth):
    """Rows by status, and how many stored vectors differ from the truth."""
    with open(out, "rb") as f, open(truth, "rb") as t:
        m = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        _, rows, _, offset, dim, _ = struct.unpack("<8sQQQII", m[:40])
        want, status, stride = t.read(), m[40:40 + rows], dim * 4
        wrong = sum(status[i] in (1, 3) and m[offset + i * stride:offset + (i + 1) * stride]
                    != want[i * stride:(i + 1) * stride] for i in range(rows))
        # The truth holds zeros exactly where the mock refuses the text.
        zero = bytes(stride)
        unfair = sum(status[i] == 2 and want[i * stride:(i + 1) * stride] != zero for i in range(rows))
        return {"stored": status.count(1) + status.count(3), "refused": status.count(2),
                "missing": status.count(0), "wrong_vectors": wrong,
                "wrongly_refused": unfair}


class Bench:
    def __init__(self, args):
        self.a = args
        os.makedirs(args.work, exist_ok=True)

    def path(self, name):
        return os.path.join(self.a.work, name)

    def corpus(self, docs, refused=0):
        path = self.path(f"corpus-{docs}-{refused}.txt")
        if not os.path.exists(path):
            r = random.Random(4175)
            # The last document is always among the refused ones.
            bad = {docs - 1, *r.sample(range(docs - 1), refused - 1)} if refused else set()
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                for i in range(docs):
                    text = f"doc {i} " + " ".join(r.choices(WORDS, k=r.randint(5, 40)))
                    f.write(text + (" " + POISON if i in bad else "") + "\n")
        return path

    def truth(self, corpus, dim):
        path = f"{corpus}.{dim}.f32"
        if not os.path.exists(path):
            subprocess.run([self.a.mock, "-truth", path, "-corpus", corpus, "-dim", str(dim)], check=True)
        return path

    def serve(self, *flags):
        p = subprocess.Popen([self.a.mock, *flags], stdout=subprocess.PIPE, text=True)
        self.origin = "http://" + p.stdout.readline().strip()
        return p

    def stats(self):
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        return json.load(opener.open(self.origin + "/stats", timeout=5))

    def client(self, design, corpus, out, dim, batch, *flags):
        cmd = [self.a.vxembed, "baseline" if design == "baseline" else "run",
               "--corpus", corpus, "--out", out, "--dim", str(dim), "--batch", str(batch),
               "--base-url", self.origin + "/v1/publishers/google", *flags]
        if design == "dom":
            cmd += ["--decoder", "dom"]
        env = {k: v for k, v in os.environ.items() if not k.startswith("GOOGLE_")}
        # A file rather than a second pipe, which could fill up unread.
        self.err = tempfile.TemporaryFile("w+", dir=self.a.work)
        return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=self.err, text=True, env=env)

    def finish(self, p):
        out = p.stdout.read()
        _, status, usage = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status)
        r = {"exit": p.returncode, "cpu_s": round(usage.ru_utime + usage.ru_stime, 2),
             "peak_rss_mb": round(usage.ru_maxrss / 1024, 1),
             # A child's peak starts at ours, so lower readings are not possible.
             "rss_floor_mb": round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024, 1)}
        self.err.seek(0)
        r.update(json.loads(out) if out.strip() else {"error": self.err.read().strip()[:300]})
        return r

    def verify(self, out, truth):
        # In a process of its own, to keep the floor above low.
        with multiprocessing.get_context("fork").Pool(1) as pool:
            return pool.apply(check, (out, truth))

    def once(self, name, design, docs, dim, batch, server, client=(), refused=0, token=False):
        corpus = self.corpus(docs, refused)
        truth = self.truth(corpus, dim)
        out = self.path(f"out-{name}-{design}-{time.time_ns()}.vx")
        if token:
            tf = self.path(f"token-{time.time_ns()}")
            server, client = [*server, "-token-file", tf], [*client, "--token-file", tf]
        srv = self.serve("-dim", str(dim), "-max-batch", str(batch), *server)
        try:
            r = self.finish(self.client(design, corpus, out, dim, batch, *client))
            r = {"scenario": name, "design": design, **r, "server": self.stats(), **self.verify(out, truth)}
        finally:
            srv.kill()
            srv.wait()
        os.truncate(out, 0)  # keep the disk small; the check is done
        print(json.dumps(r), flush=True)
        return r

    def repeat(self, name, docs, dim, batch, server, designs=("baseline", "dom", "stream"), **kw):
        runs = {d: [] for d in designs}
        for _ in range(self.a.runs):
            for d in designs:  # interleaved, so drift hits every design alike
                runs[d].append(self.once(name, d, docs, dim, batch, server, **kw))
        for d, rs in runs.items():
            ms = [r["ms"] for r in rs if "ms" in r]
            if ms:
                print(json.dumps({"summary": name, "design": d, "ms_median": statistics.median(ms),
                                  "ms_min": min(ms), "ms_max": max(ms),
                                  "cpu_s_median": statistics.median(r["cpu_s"] for r in rs),
                                  "rss_mb_max": max(r["peak_rss_mb"] for r in rs)}), flush=True)

    # Scenarios

    def batch(self):
        """text-embedding style: 250 texts per request, 768 values."""
        self.repeat("batch", 20000, 768, 250, ["-latency", "200ms"])

    def single(self):
        """gemini-embedding-001 style: one text per request, 3072 values."""
        self.repeat("single", 600, 3072, 1, ["-latency", "60ms"])

    def nolatency(self):
        """What is left when the service answers at once: client and mock CPU."""
        self.repeat("nolatency", 20000, 768, 250, [])

    def large(self):
        """Peak memory on a bigger corpus."""
        self.a.runs, runs = 1, self.a.runs
        self.repeat("large", 60000, 768, 250, ["-latency", "50ms"])
        self.a.runs = runs

    def adverse(self):
        """Quota, outages, cut and stalled connections, short answers, bad
        documents and expiring tokens, all in one run."""
        self.repeat("adverse", 20000, 768, 100,
                    ["-latency", "50ms", "-capacity", "12", "-p429", "0.05", "-p503", "0.05", "-pcut", "0.04",
                     "-pmissing", "0.04", "-pstall", "0.02", "-token-uses", "60"],
                    client=["--timeout-ms", "2000", "--attempts", "12"], refused=7, token=True)

    def controls(self):
        """Mistakes that must end the run rather than corrupt or refuse documents."""
        self.checker()
        wrong = self.path("wrong-token")
        with open(wrong, "w") as f:
            f.write("WRONG")
        self.once("refusals-start-midway", "stream", 20000, 768, 100, ["-refuse-after", "50"], refused=7)
        self.once("refused-at-the-end", "stream", 300, 768, 100, [],
                  client=["--workers", "1"], refused=10)
        self.once("wrong-dimension", "stream", 1000, 768, 250, ["-dim", "256", "-any-dim"])
        self.once("every-request-refused", "stream", 1000, 768, 250, ["-dim", "256"])
        self.once("wrong-token", "stream", 1000, 768, 250, ["-token-file", self.path("unused-token")],
                  client=["--token-file", wrong, "--attempts", "3"])

    def checker(self):
        """The comparison itself must notice one flipped bit and two swapped rows."""
        corpus, out = self.corpus(500), self.path(f"out-checker-{time.time_ns()}.vx")
        truth, dim = self.truth(corpus, 768), 768
        srv = self.serve("-dim", str(dim))
        try:
            self.finish(self.client("stream", corpus, out, dim, 250))
        finally:
            srv.kill()
            srv.wait()
        seen = [self.verify(out, truth)["wrong_vectors"]]
        with open(out, "r+b") as f:
            f.seek(24)
            data, stride = struct.unpack("<Q", f.read(8))[0], dim * 4
            f.seek(data + 7 * stride + 100)
            b = f.read(1)[0]
            f.seek(-1, 1)
            f.write(bytes([b ^ 1]))
            f.flush()
            seen.append(self.verify(out, truth)["wrong_vectors"])
            f.seek(data + 20 * stride)
            two = f.read(2 * stride)
            f.seek(-2 * stride, 1)
            f.write(two[stride:] + two[:stride])
            f.flush()
            seen.append(self.verify(out, truth)["wrong_vectors"])
        print(json.dumps({"scenario": "checker", "wrong_vectors_after_0_1_3_faults": seen, "ok": seen == [0, 1, 3]}), flush=True)

    def kill(self):
        """SIGKILL a run several times, resume it, and count what was paid twice."""
        docs, dim, batch, workers = 40000, 768, 100, 16
        corpus = self.corpus(docs)
        truth = self.truth(corpus, dim)
        out = self.path(f"out-kill-{time.time_ns()}.vx")
        srv = self.serve("-dim", str(dim), "-latency", "150ms")
        kills = 0
        try:
            while True:
                p = self.client("stream", corpus, out, dim, batch, "--workers", str(workers))
                try:
                    p.wait(timeout=0.7 if kills < 4 else 120)
                except subprocess.TimeoutExpired:
                    p.send_signal(signal.SIGKILL)
                    self.finish(p)
                    kills += 1
                    print(json.dumps({"scenario": "kill", "kills": kills, **self.verify(out, truth)}), flush=True)
                    continue
                r = {"ms": json.loads(p.stdout.read())["ms"], "exit": p.returncode}
                break
            s = self.stats()
            v = self.verify(out, truth)
            print(json.dumps({"scenario": "kill", "kills": kills, "last_run": r, **v,
                              "rows_paid_twice": s["rows_served"] - docs,
                              "bound": kills * workers * batch, "server": s}), flush=True)
        finally:
            srv.kill()
            srv.wait()
        os.truncate(out, 0)

    def parse(self):
        """CPU time to decode one 250 x 768 response body."""
        path = self.path("sample.json")
        with open(path, "wb") as f:
            subprocess.run([self.a.mock, "-sample", "250"], stdout=f, check=True)
        subprocess.run([self.a.vxembed, "parse-bench", "--corpus", path], check=True, stderr=sys.stdout)


SCENARIOS = ["parse", "batch", "single", "nolatency", "large", "adverse", "controls", "kill"]

if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work", required=True)
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--vxembed", default=os.path.join(HERE, "zig-out/bin/vxembed"))
    ap.add_argument("--mock", default=os.path.join(HERE, "zig-out/bin/mock"))
    ap.add_argument("scenario", nargs="+", choices=["all", *SCENARIOS])
    args = ap.parse_args()
    bench = Bench(args)
    sys.stdout.reconfigure(line_buffering=True)
    for s in SCENARIOS if "all" in args.scenario else args.scenario:
        getattr(bench, s)()
