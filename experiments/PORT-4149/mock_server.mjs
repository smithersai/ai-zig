// Local stand-in for the Cohere v2 endpoints this slice uses. Text similarity is
// lexical: each token maps to a fixed random direction, so rankings are checkable
// but say nothing about the quality of Cohere's models.
import { createServer } from "node:http";

const DIMS = 1024;
const directions = new Map();
const requests = { embed: 0, rerank: 0, chat: 0 };

function direction(token) {
  let d = directions.get(token);
  if (d) return d;
  let state = 2166136261;
  for (const ch of token) state = Math.imul(state ^ ch.codePointAt(0), 16777619) >>> 0;
  d = new Float32Array(DIMS);
  for (let i = 0; i < DIMS; i++) {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    d[i] = ((t ^ (t >>> 14)) >>> 0) / 2 ** 32 - 0.5;
  }
  directions.set(token, d);
  return d;
}

const tokens = (text) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];
// Numbers identify a locker, so they weigh more than ordinary words.
const weight = (token) => (/^\d+$/.test(token) ? 3 : 1);

function embed(text) {
  const v = new Float32Array(DIMS);
  for (const token of tokens(text)) {
    const d = direction(token), w = weight(token);
    for (let i = 0; i < DIMS; i++) v[i] += w * d[i];
  }
  const norm = Math.hypot(...v) || 1;
  return v.map((x) => x / norm);
}

const encode = {
  float: (v) => Array.from(v, (x) => Number(x.toFixed(8))),
  int8: (v) => Array.from(v, (x) => Math.max(-127, Math.min(127, Math.round(x * 1024)))),
  ubinary: (v) => Array.from({ length: DIMS / 8 }, (_, b) => {
    let byte = 0;
    for (let i = 0; i < 8; i++) byte = (byte << 1) | (v[b * 8 + i] > 0 ? 1 : 0);
    return byte;
  }),
};

function rerank({ query, documents, top_n }, mode) {
  const wanted = new Set(tokens(query));
  const score = (doc) => {
    let hit = 0, all = 0;
    for (const t of wanted) { all += weight(t); if (tokens(doc).includes(t)) hit += weight(t); }
    return hit / all;
  };
  const results = documents.map((d, index) => ({ index, relevance_score: score(d) }))
    .sort((a, b) => b.relevance_score - a.relevance_score || a.index - b.index).slice(0, top_n);
  if (mode === "ghost") results[0].index = documents.length;
  return { id: "r", results };
}

async function chat({ documents }, mode, res) {
  const source = documents[0];
  const quote = source.data.text.match(/the .* badge/)?.[0] ?? source.data.text;
  const prefix = "According to the café log 🌊, it holds ";
  const start = [...prefix].length;
  const citation = {
    start, end: start + [...quote].length,
    text: mode === "tampered" ? quote.replace("the", "one") : quote,
    sources: [{ type: "document", id: source.id, document: source.data }],
  };
  const events = [
    { type: "message-start", id: "m", delta: { message: { role: "assistant", content: [], citations: [] } } },
    ...[prefix, quote, "."].map((text) => ({ type: "content-delta", index: 0, delta: { message: { content: { text } } } })),
    { type: "citation-start", index: 0, delta: { message: { citations: citation } } },
    { type: "citation-end", index: 0 },
    { type: "message-end", delta: { finish_reason: "COMPLETE", usage: {} } },
  ];
  if (mode === "cut") events.pop();
  const bytes = Buffer.from(events.map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join(""));
  res.writeHead(200, { "content-type": "text/event-stream" });
  // 37-byte writes split lines, JSON and multi-byte characters.
  for (let i = 0; i < bytes.length; i += 37) {
    res.write(bytes.subarray(i, i + 37));
    await new Promise(setImmediate);
  }
  res.end();
}

const server = createServer(async (req, res) => {
  const json = (status, value) => { res.writeHead(status, { "content-type": "application/json" }); res.end(JSON.stringify(value)); };
  try {
    const parts = req.url.split("/").filter(Boolean);
    if (parts[0] === "requests") return json(200, requests);
    const endpoint = parts.at(-1), mode = parts.length === 3 ? parts[0] : "";
    const chunks = [];
    for await (const c of req) chunks.push(c);
    if (req.headers.authorization !== "Bearer local-fixture") return json(401, { message: "invalid api token" });
    if (mode === "limited") return json(429, { message: "rate limited" });
    const body = JSON.parse(Buffer.concat(chunks));
    if (endpoint in requests) requests[endpoint]++;
    if (endpoint === "embed") {
      if (body.texts.length > 96) return json(400, { message: "too many texts" });
      const vectors = body.texts.map(embed);
      return json(200, { id: "e", embeddings: Object.fromEntries(body.embedding_types.map((t) => [t, vectors.map(encode[t])])) });
    }
    if (endpoint === "rerank") return json(200, rerank(body, mode));
    if (endpoint === "chat") return await chat(body, mode, res);
    json(404, { message: "not found" });
  } catch (error) {
    json(400, { message: String(error) });
  }
});
server.listen(Number(process.argv[2] ?? 8149), "127.0.0.1", () => console.log("ready"));
