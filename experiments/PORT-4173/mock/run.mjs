// Side-by-side benchmark on loopback. From experiments/PORT-4173:
//   zig build -Doptimize=ReleaseFast && node mock/run.mjs
// Options: --only=<substring> --repeat=N --bin=PATH --json=PATH --tls=DIR
// --fuzz=N replaces the scenarios with N seeded random fault schedules.
// --tls runs one wss scenario using DIR/{key,cert}.pem for localhost (REST stays http).
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { startMock } from "./server.mjs";

const opt = Object.fromEntries(process.argv.slice(2).map((a) => a.replace(/^--/, "").split(/=(.*)/s).slice(0, 2)));
const bin = opt.bin ?? new URL("../zig-out/bin/gladia-live-bench", import.meta.url).pathname;
const flaky = { outages: [[4100, 300], [12300, 1500], [21700, 3000]] };
const talk = ["--seconds", "30"];
const hour = ["--seconds", "3600", "--speed", "0"];

const scenarios = [
  ["clean/original", "original", talk, {}],
  ["clean/batch", "batch", talk, {}],
  ["clean/chunked", "chunked", talk, {}],
  ["clean/live", "live", talk, {}],
  ["drops/batch", "batch", talk, flaky],
  ["drops/chunked", "chunked", talk, flaky],
  ["drops/live", "live", talk, flaky],
  ["drops/live CONTROL no replay", "live", [...talk, "--no-replay"], flaky],
  // The 5 s chunks above always end in silence and miss every outage; these do not.
  ["mid-word-cuts/chunked", "chunked", [...talk, "--chunk-ms", "5200"], {}],
  ["cut-at-upload/chunked", "chunked", talk, { outages: [[9900, 1500]] }],
  ["cut-at-upload/live", "live", talk, { outages: [[9900, 1500]] }],
  ["silent-peer/live", "live", talk, { silences: [9050] }],
  ["cut-at-stop/live", "live", talk, { outages: [[30080, 800]] }],
  ["ack-loss/live", "live", talk, { ...flaky, ackLoss: true, ackMs: 400 }],
  ["ack-loss/live CONTROL no realign", "live", [...talk, "--no-realign"], { ...flaky, ackLoss: true, ackMs: 400 }],
  ["short-journal/live CONTROL", "live", [...talk, "--journal-ms", "1000"], flaky],
  ["hour-unpaced/batch", "batch", hour, { ackMs: 5 }],
  ["hour-unpaced/live", "live", hour, { ackMs: 5 }],
];
if (opt.tls) {
  const tls = { key: readFileSync(`${opt.tls}/key.pem`), cert: readFileSync(`${opt.tls}/cert.pem`) };
  scenarios.splice(0, Infinity, ["wss-drops/live", "live", [...talk, "--ca", `${opt.tls}/cert.pem`], { ...flaky, tls }]);
}

if (opt.fuzz) {
  // Seeded random cuts and dead peers at 5x speed; odd seeds also lose acks.
  scenarios.length = 0;
  for (let seed = 1; seed <= Number(opt.fuzz); seed++) {
    let x = seed * 2654435761 % 2 ** 32;
    const random = () => (x = (x * 1664525 + 1013904223) % 2 ** 32) / 2 ** 32;
    const outages = Array.from({ length: 4 }, (_, i) => [300 + i * 1400 + random() * 700, random() * 600]);
    scenarios.push([`fuzz-${seed}/live`, "live", ["--seconds", "30", "--speed", "5"],
      { outages, silences: seed % 3 ? [] : [2000 + random() * 1000], ackLoss: seed % 2 === 1, ackMs: 20 + random() * 80 }]);
  }
}

function bench(mode, base, args) {
  return new Promise((resolve) => {
    const p = spawn(bin, [mode, base, ...args], { stdio: ["ignore", "pipe", "inherit"] });
    const killer = setTimeout(() => p.kill("SIGKILL"), 300_000);
    let out = "";
    p.stdout.on("data", (d) => (out += d));
    p.on("close", (code, signal) => {
      clearTimeout(killer);
      try { resolve(JSON.parse(out)); } catch { resolve({ err: `exit ${code ?? signal}`, stats: {} }); }
    });
  });
}

const rows = [];
const ms = (x) => (x == null ? "-" : Math.round(x));
console.log("scenario | words final exact | garbled repeated | seen live | first ms | p50 | p95 | max | after-stop ms | RSS MB | reconnects dup-bytes refused-bytes | error");
for (const [name, mode, args, faults] of scenarios) {
  if (opt.only && !name.includes(opt.only)) continue;
  for (let i = 0; i < Number(opt.repeat ?? 1); i++) {
    const mock = await startMock(faults);
    const r = await bench(mode, mock.base, args);
    mock.close();
    rows.push({ name, run: i, ...r, server: mock.seen });
    console.log([name, `${r.final_correct}/${r.words} ${r.final_exact}`, `${r.final_garbled} ${r.final_repeated}`, r.live_correct,
      ms(r.first_caption_ms), ms(r.p50_ms), ms(r.p95_ms), ms(r.max_ms), ms(r.total_ms - r.capture_ms), (r.peak_rss_kb / 1024).toFixed(1),
      `${Math.max(0, (r.stats.connects ?? 0) - 1)} ${r.stats.duplicated_bytes} ${r.refused_bytes}`, r.err || "-"].join(" | "));
  }
}
if (opt.json) writeFileSync(opt.json, JSON.stringify(rows, null, 1));
