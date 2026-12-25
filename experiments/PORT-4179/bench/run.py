"""Runs every design on identical input against the mock and checks the audio.

python3 bench/run.py --bench zig-out/bin/bench --out DIR [--trials 5]
Needs the `websockets` package, used only by the mock server.
"""
import argparse
import array
import concurrent.futures
import json
import pathlib
import statistics
import subprocess
import sys
import urllib.request

import speech

TEXT = (
    "Your train to the coast leaves at noon, so there is time for breakfast by the canal. "
    "The bakery on Mill Street sells a well-known rye loaf, and it takes 15% off before nine. "
    "If the rain holds, walk the towpath to the old lock and count the painted boats. "
    "Otherwise take the tram."
)
SCENARIOS = {
    "typical": dict(rtt=40, token=30),
    "far network": dict(rtt=150, token=30),
    "slow model": dict(rtt=40, token=250),
    "slow model, far": dict(rtt=150, token=250),
}
DESIGNS = ["whole", "sentence", "http", "duplex"]
HERE = pathlib.Path(__file__).parent


def source_words_heard(tones, text):
    """Counts source tokens fully heard; raises if any tone is wrong, lost or repeated."""
    expected = speech.spoken_words(text)
    assert len(tones) <= len(expected), f"{len(tones)} tones, expected at most {len(expected)}"
    heard = 0
    for (hz, ms), (word, token) in zip(tones, expected):
        assert abs(hz - speech.frequency(word)) < 6 and abs(ms - speech.tone_ms(word)) < 3, (word, hz, ms)
        if token is not None:
            heard = token + 1
    return heard


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--bench", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--trials", type=int, default=5)
    p.add_argument("--latency-ms", type=int, default=150)
    p.add_argument("--speedup", type=float, default=4)
    p.add_argument("--cert")
    p.add_argument("--key")
    p.add_argument("--only")
    args = p.parse_args()
    out = pathlib.Path(args.out)
    server = [sys.executable, str(HERE / "mock.py"), f"--latency-ms={args.latency_ms}", f"--speedup={args.speedup}"]
    if args.cert:
        server += ["--cert", args.cert, "--key", args.key]
    mock = subprocess.Popen(server, stdout=subprocess.PIPE, text=True)
    assert mock.stdout.readline() == "ready\n"
    records = []

    def one(section, design, trial, rtt=40, token=30, extra="", **flags):
        sid = f"{section}-{design}-{trial}".replace(" ", "_").replace(",", "")
        url = flags.pop("url", f"http://127.0.0.1:{8791 if design == 'duplex' else 8792}")
        pcm = out / f"{sid}.pcm"
        cmd = [args.bench, f"--design={design}", f"--url={url}", f"--text={TEXT}", f"--out={pcm}",
               f"--header=sid={sid};rtt={rtt}{extra}", f"--token-ms={token}"]
        cmd += [f"--{k.replace('_', '-')}={v}" for k, v in flags.items()]
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        r = dict(section=section, design=design, trial=trial, sid=sid)
        if done.returncode != 0:
            return r | {"error": done.stderr.strip().splitlines()[0][:200]}
        r |= json.loads(done.stdout.strip().splitlines()[-1])
        if design != "today":
            samples = array.array("h", pcm.read_bytes())
            try:
                r["words_played"] = source_words_heard(speech.decode(samples), TEXT)
            except AssertionError as e:
                r["audio_error"] = str(e)
            r["words_reported"] = len(r["heard"].split())
            assert TEXT.startswith(r["heard"])
        return r

    jobs = [("today", "today", 0, {})]
    for name, s in SCENARIOS.items():
        jobs += [(name, d, t, s) for t in range(args.trials) for d in DESIGNS]
    for t, at in enumerate([400, 1700, 2950, 4300, 5600, 7100, 8800, 10500][: max(4, args.trials)]):
        jobs += [("interrupt", d, t, dict(interrupt_ms=at)) for d in DESIGNS]
    jobs += [("cold", d, t, dict(warm=0)) for t in range(args.trials) for d in ("http", "duplex")]
    jobs += [("drop", d, n, dict(extra=f";drop={n}")) for n in (3, 40, 111, 160) for d in ("sentence", "http", "duplex")]
    jobs += [("no timestamps", "duplex", t, dict(extra=";nostamps=1", interrupt_ms=3000)) for t in range(2)]
    jobs += [("refused", "duplex", 0, dict(extra=";refuse=1"))]
    if args.cert:
        jobs += [("tls", "duplex", 0, dict(url="https://localhost:8793", ca=args.cert)),
                 ("tls untrusted", "duplex", 0, dict(url="https://localhost:8793"))]
    if args.only:
        jobs = [j for j in jobs if j[0] in args.only.split(";")]
    try:
        # Runs are mostly waiting for real-time playback, so two at a time is safe.
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            futures = [pool.submit(one, *j[:3], **j[3]) for j in jobs]
            records = [f.result() for f in futures]
        stats = json.load(urllib.request.urlopen("http://127.0.0.1:8792/stats"))
    finally:
        mock.terminate()
    for r in records:
        r["server"] = stats.get(r["sid"])
    (out / "results.json").write_text(json.dumps(records, indent=1))
    report(records)


def report(records):
    total = len(TEXT.split())
    groups = {}
    for r in records:
        groups.setdefault((r["section"], r["design"]), []).append(r)
    print(f"{'scenario':<17}{'design':<10}{'n':>2}{'first audio ms':>20}{'gap ms':>8}{'words':>8}{'conns':>6}{'reqs':>5}  notes")
    for (section, design), rs in groups.items():
        ok = [r for r in rs if "error" not in r]
        if design == "today" or not ok:
            r = rs[0]
            print(f"{section:<17}{design:<10}{len(rs):>2}  " + (r.get("error") or f"{r['speech_model']}, {r['stream_audio_bytes']} audio bytes, complete={r['stream_reported_complete']}, errors={r['stream_errors']}"))
            continue
        first = [r["first_audio_ms"] for r in ok if r["first_audio_ms"] is not None]
        med = lambda k: statistics.median(k)
        spread = f"{med(first):.0f} [{min(first)}-{max(first)}]" if first else "never"
        bad = [r["audio_error"] for r in ok if "audio_error" in r]
        played = "/".join(str(v) for v in sorted({r.get("words_played", -1) for r in ok})) if section != "interrupt" else "-"
        notes = []
        if section in ("interrupt", "no timestamps"):
            err = [r["words_reported"] - r["words_played"] for r in ok]
            sent = [len(r["generated"].split()) - r["words_played"] for r in ok]
            notes = [f"heard-text error {err}", f"if all generated text is kept {sent}", f"exact={[r['heard_exact'] for r in ok]}",
                     f"server ms never played {[r['server']['generated_ms'] - r['played_ms'] for r in ok]}",
                     f"samples after interrupt {sum(r['samples_after_interrupt'] for r in ok)}"]
        elif section == "drop":
            notes = [f"lost words {[total - r.get('words_played', 0) if 'audio_error' not in r else 'audio wrong' for r in ok]}", f"reconnects {[r['reconnects'] for r in ok]}"]
        if any(r["failures"] for r in ok):
            notes.append(f"failed {[r['failures'] for r in ok]}")
        if bad:
            notes.append(f"AUDIO ERRORS {bad}")
        print(f"{section:<17}{design:<10}{len(rs):>2}{spread:>20}{med([r['gap_ms'] for r in ok]):>8.0f}{played:>8}"
              f"{med([r['server']['connections'] for r in ok]):>6.0f}{med([r['server']['requests'] for r in ok]):>5.0f}  " + "; ".join(notes))


if __name__ == "__main__":
    main()
