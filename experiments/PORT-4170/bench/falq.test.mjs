// Behaviour and negative controls. FALQ=<binary> node --test bench/falq.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { appendFileSync, readFileSync, truncateSync, writeFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { startMock } from "./mock-fal.mjs";
import { falq, verified, workspace } from "./harness.mjs";

const small = { genMs: 60, runners: 8, imageSize: 40_000 };
async function scene(options, count, make, body) {
  const mock = await startMock({ ...small, ...options });
  try { await body(mock, workspace(count, make)); } finally { mock.close(); }
}
const twoImages = (i) => ({ prompt: `p${i}`, num_images: 2 });

test("batch completes, bytes match, key never reaches the asset host", () =>
  scene({}, 20, twoImages, async (mock, ws) => {
    const r = await falq("run", mock, ws);
    assert.equal(r.code, 0, r.err);
    assert.equal(verified(ws, small.imageSize), 20);
    assert.equal(mock.stats.started, 20);
    assert.equal(mock.stats.keyLeaks, 0);
    assert.equal(readdirSync(ws.out).filter((f) => f.endsWith(".part")).length, 0);
  }));

test("rerun of a finished batch makes no requests", () =>
  scene({}, 6, undefined, async (mock, ws) => {
    await falq("run", mock, ws);
    const before = { ...mock.stats };
    assert.equal((await falq("run", mock, ws)).code, 0);
    assert.deepEqual(mock.stats, before);
  }));

test("a damaged output is fetched again without a new generation", () =>
  scene({}, 4, undefined, async (mock, ws) => {
    await falq("run", mock, ws);
    const path = join(ws.out, "shot-2-0.png");
    const b = readFileSync(path); b[100] ^= 1; writeFileSync(path, b);
    assert.equal(verified(ws, small.imageSize), 3);
    assert.equal((await falq("run", mock, ws)).code, 0);
    assert.equal(verified(ws, small.imageSize), 4);
    assert.equal(mock.stats.started, 4);
  }));

test("a changed prompt under the same name is a new purchase", () =>
  scene({}, 2, undefined, async (mock, ws) => {
    await falq("run", mock, ws);
    ws.jobs[0].input.prompt = "something else";
    writeFileSync(ws.file, ws.jobs.map((j) => JSON.stringify(j)).join("\n"));
    assert.equal((await falq("run", mock, ws)).code, 0);
    assert.equal(mock.stats.started, 3);
    assert.equal(verified(ws, small.imageSize), 2);
  }));

test("429 and status 500 are ridden out without extra generations", () =>
  scene({ reject429: 5, status500: 5 }, 8, undefined, async (mock, ws) => {
    const r = await falq("run", mock, ws);
    assert.equal(r.code, 0, r.err);
    assert.equal(mock.stats.started, 8);
  }));

test("a server that stops answering is timed out, not waited on", () =>
  scene({ hangStatus: 3 }, 3, undefined, async (mock, ws) => {
    const r = await falq("run", mock, ws, ["--api-timeout-ms", "300"]);
    assert.equal(r.code, 0, r.err);
    assert.ok(r.summary.wall_ms >= 300 && r.summary.wall_ms < 3000, `${r.summary.wall_ms} ms`);
    assert.equal(mock.stats.started, 3);
  }));

test("the in-flight limit bounds what is submitted at once", () =>
  scene({}, 10, undefined, async (mock, ws) => {
    assert.equal((await falq("run", mock, ws, ["--in-flight", "3"])).code, 0);
    assert.ok(mock.stats.peakPending <= 3, `${mock.stats.peakPending}`);
    assert.equal(verified(ws, small.imageSize), 10);
  }));

test("an unanswered submit is reported, and only resent on request", () =>
  scene({ dropAfterAccept: 1 }, 3, undefined, async (mock, ws) => {
    const first = await falq("run", mock, ws);
    assert.equal(first.code, 3);
    assert.equal(first.summary.ambiguous, 1);
    assert.equal((await falq("run", mock, ws)).summary.ambiguous, 1);
    assert.equal(mock.stats.started, 3);
    assert.equal((await falq("run", mock, ws, ["--resubmit-ambiguous"])).code, 0);
    assert.equal(mock.stats.started, 4);
  }));

test("a refused prompt fails once and stays failed until asked", () =>
  scene({}, 3, (i) => ({ prompt: i === 1 ? "invalid" : `ok${i}` }), async (mock, ws) => {
    const r = await falq("run", mock, ws);
    assert.equal(r.summary.failed, 1);
    assert.match(r.err, /shot-1: failed \(422/);
    await falq("run", mock, ws);
    assert.equal(mock.stats.started, 3);
    await falq("run", mock, ws, ["--retry-failed"]);
    assert.equal(mock.stats.started, 4);
  }));

test("a deadline leaves jobs collectable", () =>
  scene({ genMs: 600 }, 4, undefined, async (mock, ws) => {
    const r = await falq("run", mock, ws, ["--deadline-ms", "200"]);
    assert.equal(r.code, 3);
    assert.equal(r.summary.unfinished, 4);
    assert.equal((await falq("run", mock, ws)).code, 0);
    assert.equal(mock.stats.started, 4);
  }));

test("a wrong key stops the run and a right one continues it", () =>
  scene({}, 3, undefined, async (mock, ws) => {
    const r = await falq("run", mock, ws, [], { key: "wrong" });
    assert.notEqual(r.code, 0);
    assert.match(r.err, /Unauthorized/);
    assert.equal((await falq("run", mock, ws)).code, 0);
    assert.equal(mock.stats.started, 3);
  }));

test("interrupted downloads continue by range only with a strong ETag", async () => {
  for (const cdnEtag of [true, false]) {
    await scene({ cdnCutBytes: 15_000, cdnEtag }, 1, undefined, async (mock, ws) => {
      const r = await falq("run", mock, ws, ["--deadline-ms", "4000"]);
      if (cdnEtag) {
        assert.equal(r.code, 0, r.err);
        assert.equal(verified(ws, small.imageSize), 1);
        assert.equal(mock.stats.cdnBytes, small.imageSize);
      } else {
        assert.equal(r.code, 3); // never spliced from unproven parts
        assert.equal(verified(ws, small.imageSize), 0);
      }
    });
  }
});

test("a torn journal tail is survived, inner damage is refused", () =>
  scene({}, 3, undefined, async (mock, ws) => {
    await falq("run", mock, ws);
    const path = join(ws.out, "falq.journal");
    appendFileSync(path, "deadbeef {\"e\":\"inte");
    const r = await falq("run", mock, ws);
    assert.equal(r.code, 0);
    assert.ok(r.summary.torn_journal_bytes > 0);
    const b = readFileSync(path); b[30] ^= 1; writeFileSync(path, b);
    const bad = await falq("run", mock, ws);
    assert.notEqual(bad.code, 0);
    assert.match(bad.err, /JournalCorrupt/);
    assert.equal(mock.stats.started, 3);
    // Control: without the journal the engine really would buy everything again.
    truncateSync(path, 0);
    assert.equal((await falq("run", mock, ws)).code, 0);
    assert.equal(mock.stats.started, 6);
  }));

test("ai.generateImage: today fails, both alternatives return the same bytes", () =>
  scene({}, 0, undefined, async (mock, ws) => {
    const r = await falq("sdk", mock, ws);
    assert.equal(r.code, 0, r.err);
    const lines = r.out.trim().split("\n");
    assert.equal(lines[0], "today: NoSuchModel");
    const hashes = (who) => lines.filter((l) => l.startsWith(`${who}:`)).map((l) => l.split(": ")[1]);
    assert.equal(hashes("sync").length, 2);
    assert.deepEqual(hashes("queue"), hashes("sync"));
    assert.deepEqual(hashes("queue-again"), hashes("sync"));
    assert.equal(mock.stats.started, 2);
  }));

test("SIGKILL at 60 points across the run never buys a job twice", async (t) => {
  let ambiguous = 0, killed = 0;
  for (let i = 0; i < 60; i++) {
    await scene({ runners: 4, genMs: 30 }, 12, undefined, async (mock, ws) => {
      const at = performance.now() + 2 + i * 3;
      const first = await falq("run", mock, ws, [], { killWhen: () => performance.now() >= at });
      if (first.signal === "SIGKILL") killed++;
      const r = (await falq("run", mock, ws)).summary;
      assert.equal(r.done + r.ambiguous, 12);
      assert.equal(verified(ws, small.imageSize), r.done);
      assert.ok(mock.stats.started <= 12, `${mock.stats.started} started`);
      ambiguous += r.ambiguous;
    });
  }
  assert.ok(killed > 20, `only ${killed} runs were killed`);
  t.diagnostic(`${killed} of 60 runs killed, ${ambiguous} of 720 jobs left for a human to decide`);
});
