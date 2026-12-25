// Loopback stand-in for fal's documented queue and synchronous endpoints.
// Synthetic behaviour only: no provider traffic, no real models.
//
// `started` counts generations a runner began, which is what gets billed. It is
// an assumption that a generation keeps running after a client disconnects.
import http from "node:http";
import { createHash } from "node:crypto";

export const KEY = "synthetic-test-key";

/** Deterministic pseudo-image so every client can be checked byte for byte. */
export function imageBytes(model, input, index, size) {
  const out = Buffer.allocUnsafe(size);
  const seed = createHash("sha256").update(`${model}\0${JSON.stringify(input)}\0${index}`).digest();
  let x = seed.readUInt32LE(0) | 1;
  const words = size >>> 2;
  for (let i = 0; i < words; i++) {
    x ^= x << 13; x ^= x >>> 17; x ^= x << 5;
    out.writeInt32LE(x | 0, i * 4);
  }
  for (let i = words * 4; i < size; i++) out[i] = i & 255;
  return out;
}
export const sha256 = (b) => createHash("sha256").update(b).digest("hex");

export async function startMock(options = {}) {
  const cfg = {
    genMs: 300, runners: 8, imageSize: 1 << 20,
    syncCutMs: 0,        // a middlebox drops blocking calls idle this long
    reject429: 0,        // refuse this many submits
    dropAfterAccept: 0,  // accept this many submits, then reset the socket
    hangStatus: 0,       // never answer this many status reads
    status500: 0,        // fail this many status reads
    cdnCutBytes: 0,      // reset every asset connection after this many bytes
    cdnEtag: true,
    ...options,
  };
  const stats = { peakPending: 0, started: 0, finished: 0, submits: 0, statusReads: 0, cdnRequests: 0, cdnBytes: 0, keyLeaks: 0, unauthorized: 0, peakConnections: 0 };
  const jobs = new Map(), assets = new Map(), waiting = [];
  let busy = 0, seq = 0, open = 0, queueOrigin, cdnOrigin;

  const pump = () => {
    while (busy < cfg.runners && waiting.length) {
      const job = waiting.shift();
      busy++; stats.started++; job.status = "IN_PROGRESS";
      setTimeout(() => {
        busy--; stats.finished++; job.status = "COMPLETED"; job.done.forEach((f) => f()); pump();
      }, cfg.genMs);
    }
  };
  const create = (model, input) => {
    const id = `req-${++seq}`;
    const job = { id, model, input, status: "IN_QUEUE", done: [] };
    jobs.set(id, job); waiting.push(job); pump();
    stats.peakPending = Math.max(stats.peakPending, waiting.length + busy);
    return job;
  };
  const result = (job) => ({
    images: Array.from({ length: job.input.num_images ?? 1 }, (_, i) => {
      const path = `/${job.id}/${i}.png`;
      assets.set(path, [job.model, job.input, i]);
      return { url: cdnOrigin + path, content_type: "image/png" };
    }),
    seed: job.input.seed ?? 0,
  });
  const send = (res, code, body, headers = {}) => {
    const text = JSON.stringify(body);
    res.writeHead(code, { "content-type": "application/json", "content-length": Buffer.byteLength(text), ...headers });
    res.end(text);
  };

  const api = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    if (req.headers.authorization !== `Key ${KEY}`) { stats.unauthorized++; return send(res, 401, { detail: "no" }); }
    const [, root, ...rest] = req.url.split("/");
    const path = rest.join("/");

    if (root === "sync" && req.method === "POST") {
      stats.submits++;
      const job = create(path, JSON.parse(Buffer.concat(chunks)));
      const cut = cfg.syncCutMs && setTimeout(() => req.socket.destroy(), cfg.syncCutMs);
      job.done.push(() => { clearTimeout(cut); if (!req.socket.destroyed) send(res, 200, result(job)); });
      return;
    }
    if (root === "queue" && req.method === "POST") {
      stats.submits++;
      if (cfg.reject429 > 0) { cfg.reject429--; return send(res, 429, { detail: "slow down" }, { "retry-after": "0" }); }
      const job = create(path, JSON.parse(Buffer.concat(chunks)));
      if (cfg.dropAfterAccept > 0) { cfg.dropAfterAccept--; return req.socket.destroy(); }
      // Like the real service, request URLs use the app id, not the full endpoint.
      const url = `${queueOrigin}/queue/${path.split("/").slice(0, 2).join("/")}/requests/${job.id}`;
      return send(res, 200, { request_id: job.id, status_url: `${url}/status`, response_url: url, queue_position: 0 });
    }
    const m = /\/requests\/([^/]+)(\/status)?$/.exec(req.url);
    const job = m && jobs.get(m[1]);
    if (!job) return send(res, 404, { detail: "not found" });
    if (m[2]) {
      stats.statusReads++;
      if (cfg.hangStatus > 0) { cfg.hangStatus--; return; }
      if (cfg.status500 > 0) { cfg.status500--; return send(res, 500, { detail: "oops" }); }
      return send(res, job.status === "COMPLETED" ? 200 : 202, { status: job.status, request_id: job.id });
    }
    if (job.status !== "COMPLETED") return send(res, 400, { detail: "still in progress" });
    if (job.input.prompt === "invalid") return send(res, 422, { detail: "prompt refused" });
    send(res, 200, result(job));
  });

  const cdn = http.createServer((req, res) => {
    stats.cdnRequests++;
    if (req.headers.authorization) stats.keyLeaks++;
    const spec = assets.get(req.url);
    if (!spec) { res.writeHead(404); return res.end(); }
    let body = imageBytes(...spec, cfg.imageSize);
    const etag = `"${sha256(req.url).slice(0, 16)}"`;
    const headers = { "content-type": "image/png", ...(cfg.cdnEtag && { etag }) };
    const range = /^bytes=(\d+)-$/.exec(req.headers.range ?? "");
    let code = 200;
    if (range && req.headers["if-range"] === etag && cfg.cdnEtag) {
      headers["content-range"] = `bytes ${range[1]}-${body.length - 1}/${body.length}`;
      body = body.subarray(+range[1]); code = 206;
    }
    headers["content-length"] = body.length;
    res.writeHead(code, headers);
    if (cfg.cdnCutBytes && body.length > cfg.cdnCutBytes) {
      stats.cdnBytes += cfg.cdnCutBytes;
      return res.write(body.subarray(0, cfg.cdnCutBytes), () => req.socket.destroy());
    }
    stats.cdnBytes += body.length;
    res.end(body);
  });

  const listen = (s) => new Promise((ok) => s.listen(0, "127.0.0.1", () => ok(`http://127.0.0.1:${s.address().port}`)));
  api.on("connection", (s) => { stats.peakConnections = Math.max(stats.peakConnections, ++open); s.on("close", () => open--); });
  queueOrigin = await listen(api);
  cdnOrigin = await listen(cdn);
  return {
    cfg, stats, queueUrl: `${queueOrigin}/queue`, syncUrl: `${queueOrigin}/sync`,
    close() { for (const s of [api, cdn]) { s.closeAllConnections(); s.close(); } },
  };
}
