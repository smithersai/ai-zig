import { spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { KEY, imageBytes, sha256 } from "./mock-fal.mjs";

export const BIN = resolve(process.env.FALQ ?? "zig-out/bin/falq");
const TMP = resolve(process.env.FALQ_TMP ?? ".zig-cache/falq-bench");

export function workspace(count, make = (i) => ({ prompt: `synthetic subject ${i}`, seed: i })) {
  mkdirSync(TMP, { recursive: true });
  const root = mkdtempSync(join(TMP, "case-"));
  const jobs = Array.from({ length: count }, (_, i) => ({ name: `shot-${i}`, model: "fal-ai/flux/dev", input: make(i) }));
  const file = join(root, "jobs.jsonl");
  writeFileSync(file, jobs.map((j) => JSON.stringify(j)).join("\n") + "\n");
  return { root, jobs, file, out: join(root, "out") };
}

/** Runs falq; `killWhen` is polled and triggers SIGKILL once true. */
export function falq(mode, mock, ws, args = [], { killWhen, key = KEY } = {}) {
  const argv = [mode, "--out", ws.out, "--queue-url", mock.queueUrl, "--sync-url", mock.syncUrl, ...(mode === "sdk" ? [] : ["--jobs", ws.file]), ...args];
  return new Promise((ok) => {
    const p = spawn(BIN, argv, { env: { FAL_KEY: key }, stdio: ["ignore", "pipe", "pipe"] });
    let out = "", err = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (err += d));
    const t = killWhen && setInterval(() => killWhen() && p.kill("SIGKILL"), 2);
    p.on("close", (code, signal) => {
      clearInterval(t);
      let summary = null;
      try { summary = JSON.parse(out.trim().split("\n").at(-1)); } catch {}
      ok({ code, signal, out, err, summary });
    });
  });
}

/** Number of jobs whose every image is byte-identical to what the mock made. */
export function verified(ws, size) {
  return ws.jobs.filter((j) => {
    for (let i = 0; i < (j.input.num_images ?? 1); i++) {
      const path = join(ws.out, `${j.name}-${i}.png`);
      if (!existsSync(path)) return false;
      if (sha256(readFileSync(path)) !== sha256(imageBytes(j.model, j.input, i, size))) return false;
    }
    return true;
  }).length;
}
