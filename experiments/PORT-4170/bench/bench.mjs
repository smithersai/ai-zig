// Side-by-side measurements. FALQ=<binary> node bench/bench.mjs [repeats]
import { startMock } from "./mock-fal.mjs";
import { falq, verified, workspace } from "./harness.mjs";

const repeats = +(process.argv[2] ?? 5);
const median = (xs) => xs.toSorted((a, b) => a - b)[xs.length >> 1];
const rows = [];

async function measure(name, options, count, modes, drive) {
  for (const [label, mode, args] of modes) {
    const runs = [];
    for (let i = 0; i < repeats; i++) {
      const mock = await startMock(options);
      const ws = workspace(count);
      const t = performance.now();
      const r = await drive(mode, mock, ws, args);
      runs.push({ ms: performance.now() - t, rss: r.summary?.peak_rss_kb ?? 0, ok: verified(ws, mock.cfg.imageSize), ...mock.stats });
      mock.close();
    }
    const col = (k) => runs.map((r) => r[k]);
    const span = (k) => { const v = col(k), lo = Math.min(...v), hi = Math.max(...v); return lo === hi ? `${lo}` : `${lo}-${hi}`; };
    rows.push({
      case: name, client: label, "ms median": Math.round(median(col("ms"))), "ms range": `${Math.round(Math.min(...col("ms")))}-${Math.round(Math.max(...col("ms")))}`,
      "correct jobs": `${span("ok")}/${count}`, "generations bought": span("started"), "peak conns": span("peakConnections"),
      "peak RSS MB": +(median(col("rss")) / 1024).toFixed(1), "CDN MB": +(median(col("cdnBytes")) / 1e6).toFixed(1),
    });
  }
}

const w = (n) => ["--workers", `${n}`];
const once = (mode, mock, ws, args) => falq(mode, mock, ws, args);
const MB = 1 << 20;

await measure("healthy: 48 jobs, 1 s each, 16 runners, 1 MB", { genMs: 1000, runners: 16, imageSize: MB }, 48,
  [["sync x1", "sync", w(1)], ["sync x8", "sync", w(8)], ["sync x48", "sync", w(48)], ["queue x8", "run", w(8)]], once);

await measure("healthy: 1 job, 1 s, 1 MB", { genMs: 1000, runners: 1, imageSize: MB }, 1,
  [["sync x1", "sync", w(1)], ["queue x8", "run", w(8)]], once);

await measure("blocking calls cut after 600 ms", { genMs: 1000, runners: 16, imageSize: MB, syncCutMs: 600 }, 16,
  [["sync x16", "sync", w(16)], ["queue x8", "run", w(8)]], once);

// SIGKILL when a third of the generations have finished, then run again.
await measure("killed mid-batch, then rerun", { genMs: 500, runners: 8, imageSize: MB }, 24,
  [["sync x24", "sync", w(24)], ["queue x8", "run", w(8)]],
  async (mode, mock, ws, args) => {
    const first = await falq(mode, mock, ws, args, { killWhen: () => mock.stats.finished >= 8 });
    if (first.signal !== "SIGKILL") throw new Error("the kill came too late");
    return falq(mode, mock, ws, args);
  });

await measure("4 assets of 64 MB", { genMs: 100, runners: 4, imageSize: 64 * MB }, 4,
  [["sync x4", "sync", w(4)], ["queue x4", "run", w(4)]], once);

await measure("32 MB asset, connection reset every 10 MB", { genMs: 100, runners: 1, imageSize: 32 * MB, cdnCutBytes: 10 * MB }, 1,
  [["sync x1", "sync", w(1)], ["queue x1", "run", w(1)]], once);

console.log(`node ${process.version}, ${repeats} repeats per row`);
console.table(rows);
