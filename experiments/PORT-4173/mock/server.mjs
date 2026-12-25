// Loopback stand-in for the Gladia v2 wire contract. Never contacts a provider.
//
// The recognizer decodes the synthetic speech from src/bench.zig: a word is a
// run of 300 ms (+-10%) of one constant sample value. Audio that is missing,
// repeated or cut yields a garbled "x" token, so transcripts expose transport
// faults exactly. Recognition delay is a fixed assumption (asrMs), identical
// for the batch and live paths; batch gets no per-second processing cost.
import http from "node:http";
import https from "node:https";
import { createHash, randomUUID } from "node:crypto";

const WORD = 4800;

class Recognizer {
  constructor(onPartial, onFinal) {
    Object.assign(this, { onPartial, onFinal, value: 0, run: 0, words: [], timed: [], odd: null, samples: 0 });
  }
  feed(bytes) {
    if (this.odd !== null) { bytes = Buffer.concat([Buffer.from([this.odd]), bytes]); this.odd = null; }
    if (bytes.length % 2) { this.odd = bytes[bytes.length - 1]; bytes = bytes.subarray(0, -1); }
    for (let i = 0; i < bytes.length; i += 2) {
      const v = bytes.readInt16LE(i);
      if (v !== this.value) { this.end(); this.value = v; this.run = 0; }
      this.run++;
      this.samples++;
      if (v >= 1000 && this.run === WORD / 2) this.onPartial?.(this.words.length, `w${v - 1000}`, this.samples);
    }
  }
  end() {
    if (this.value < 1000 || this.run < WORD * 0.1) return;
    const good = this.run >= WORD * 0.9 && this.run <= WORD * 1.1;
    const word = good ? `w${this.value - 1000}` : "x";
    this.words.push(word);
    this.timed.push({ word, start: (this.samples - this.run) / 16000, end: this.samples / 16000, confidence: 1 });
    this.onFinal?.(this.words.length - 1, word, this.samples);
  }
  finish() { this.end(); this.value = 0; this.run = 0; }
}

/**
 * faults (milliseconds since the server started listening):
 *   outages: [[start, length]]  sockets are cut and new ones refused
 *   silences: [start]           open sockets go dead without closing
 * ackLoss: audio received just before a cut is consumed though its
 *   acknowledgement never leaves; otherwise unacknowledged audio is dropped.
 */
export async function startMock({ asrMs = 100, ackMs = 50, outages = [], silences = [], ackLoss = false, tls } = {}) {
  const files = new Map(), jobs = new Map(), lives = new Map(), sockets = new Set(), timers = [];
  const seen = { uploads: 0, uploadedBytes: 0, liveBytes: 0, handshakes: 0, badKeys: 0 };
  let down = false, base, wsBase;

  const handler = (req, res) => {
    const parts = [];
    req.on("error", () => {});
    req.on("data", (d) => parts.push(d));
    req.on("end", () => {
      const reply = (code, value) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(value)); };
      if (req.headers["x-gladia-key"] !== "synthetic") { seen.badKeys++; return reply(401, { message: "bad key" }); }
      const body = Buffer.concat(parts), route = `${req.method} ${req.url}`;
      if (route === "POST /v2/upload") {
        const at = body.indexOf("data", body.indexOf("WAVEfmt "));
        if (at < 0) return reply(400, { message: "not a wav" });
        const url = `${base}/file/${randomUUID()}`;
        files.set(url, body.subarray(at + 8, at + 8 + body.readUInt32LE(at + 4)));
        seen.uploads++; seen.uploadedBytes += body.length;
        return reply(200, { audio_url: url, audio_metadata: {} });
      }
      if (route === "POST /v2/pre-recorded") {
        const audio = files.get(JSON.parse(body).audio_url);
        if (!audio) return reply(422, { message: "unknown audio_url" });
        const r = new Recognizer();
        r.feed(audio); r.finish();
        const id = randomUUID();
        jobs.set(id, { ready: Date.now() + asrMs, words: r.words });
        return reply(201, { id, result_url: `${base}/v2/pre-recorded/${id}` });
      }
      if (route === "POST /v2/live") {
        const o = JSON.parse(body);
        if (o.encoding !== "wav/pcm" || o.bit_depth !== 16 || o.sample_rate !== 16000 || !o.messages_config?.receive_acknowledgments)
          return reply(422, { message: "unsupported session" });
        const s = { id: randomUUID(), socket: null, received: 0, committed: 0, finished: false };
        const emit = (id, text, samples, final) => setTimeout(() => sendJson(s, {
          type: "transcript", session_id: s.id, created_at: new Date().toISOString(),
          data: { id: `u${id}`, is_final: final, utterance: { text, start: Math.max(0, samples / 16000 - 0.3), end: samples / 16000, language: "en", confidence: 1, channel: 0, words: [] } },
        }), asrMs);
        s.rec = new Recognizer((i, w, n) => emit(i, w, n, false), (i, w, n) => emit(i, w, n, true));
        lives.set(s.id, s);
        return reply(201, { id: s.id, created_at: new Date().toISOString(), url: `${wsBase}/v2/live?token=${s.id}` });
      }
      const [, kind, id] = req.url.match(/^\/v2\/(pre-recorded|live)\/([\w-]+)$/) ?? [];
      const job = kind === "live" ? lives.get(id) : jobs.get(id);
      if (!job) return reply(404, { message: "not found" });
      const words = kind === "live" ? job.rec.words : job.words;
      const timed = kind === "live" ? job.rec.timed : [];
      const ready = kind === "live" ? job.finished : Date.now() >= job.ready;
      reply(200, ready
        ? { id, status: "done", result: { transcription: { full_transcript: words.join(" "), utterances: [{ text: words.join(" "), start: 0, end: 0, words: timed }] } } }
        : { id, status: "processing" });
    });
  };

  const upgrade = (req, socket, head) => {
    const s = lives.get(new URL(req.url, "http://x").searchParams.get("token"));
    if (!s || s.finished) return socket.end("HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n");
    seen.handshakes++;
    const accept = createHash("sha1").update(req.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    s.socket = socket;
    s.received = s.committed; // unconsumed audio died with the previous link
    let pending = head;
    socket.on("close", () => { if (s.socket === socket) s.socket = null; });
    const drain = () => {
      while (!socket.dead && !socket.destroyed && pending.length >= 6) {
        let len = pending[1] & 0x7f, at = 2;
        if (len === 126) { if (pending.length < 8) return; len = pending.readUInt16BE(2); at = 4; }
        else if (len === 127) { if (pending.length < 14) return; len = Number(pending.readBigUInt64BE(2)); at = 10; }
        if (!(pending[1] & 0x80)) return socket.destroy();
        if (pending.length < at + 4 + len) return;
        const mask = pending.subarray(at, at + 4);
        const data = Buffer.from(pending.subarray(at + 4, at + 4 + len));
        for (let i = 0; i < len; i++) data[i] ^= mask[i & 3];
        const op = pending[0] & 15;
        pending = pending.subarray(at + 4 + len);
        if (op === 2) audio(s, socket, data);
        else if (op === 1 && JSON.parse(data).type === "stop_recording") stop(s);
      }
    };
    socket.on("data", (d) => { if (!socket.dead) { pending = pending.length ? Buffer.concat([pending, d]) : d; drain(); } });
    drain();
  };

  function audio(s, socket, data) {
    seen.liveBytes += data.length;
    const range = [s.received, s.received += data.length];
    const consume = () => { s.committed = range[1]; s.rec.feed(data); };
    if (ackLoss) consume();
    setTimeout(() => {
      if (socket.destroyed || socket.dead || s.socket !== socket) return;
      if (!ackLoss) consume();
      sendJson(s, { type: "audio_chunk", session_id: s.id, created_at: "", acknowledged: true, error: null, data: { byte_range: range, time_range: range.map((b) => b / 32000) } });
    }, ackMs);
  }

  function stop(s) {
    if (s.stopping) return;
    s.stopping = true;
    s.rec.finish();
    setTimeout(() => { s.finished = true; s.socket?.end(Buffer.from([0x88, 2, 0x03, 0xe8])); }, asrMs + 20);
  }

  function sendJson(s, value) {
    if (!s.socket || s.socket.destroyed || s.socket.dead) return; // caption lost to the outage
    const body = Buffer.from(JSON.stringify(value));
    const h = body.length < 126 ? Buffer.from([0x81, body.length]) : Buffer.from([0x81, 126, body.length >> 8, body.length & 255]);
    s.socket.write(Buffer.concat([h, body]));
  }

  // With `tls`, REST stays on http and only the WebSocket is served as wss:
  // the SDK's HttpClient cannot be given a private test CA.
  const servers = [http.createServer(handler), ...(tls ? [https.createServer(tls, handler)] : [])];
  for (const server of servers) {
    server.on("upgrade", upgrade);
    server.on("connection", (c) => {
      c.setNoDelay(true);
      c.on("error", () => {});
      if (down) return c.destroy();
      sockets.add(c);
      c.on("close", () => sockets.delete(c));
    });
    server.on("secureConnection", (c) => c.on("error", () => {}));
    server.on("tlsClientError", () => {});
    await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
  }
  base = `http://127.0.0.1:${servers[0].address().port}`;
  wsBase = tls ? `wss://localhost:${servers[1].address().port}` : base.replace("http", "ws");
  for (const [start, length] of outages) {
    timers.push(setTimeout(() => { down = true; for (const c of sockets) c.destroy(); }, start));
    timers.push(setTimeout(() => { down = false; }, start + length));
  }
  for (const start of silences)
    timers.push(setTimeout(() => { for (const s of lives.values()) if (s.socket) s.socket.dead = true; }, start));
  return { base, seen, close() { timers.forEach(clearTimeout); for (const c of sockets) c.destroy(); servers.forEach((x) => x.close()); } };
}
