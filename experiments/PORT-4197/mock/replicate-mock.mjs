// Loopback stand-in for the Replicate predictions API. It keeps the ground
// truth (every create it accepted is a charge) and injects faults by count, so
// each design meets the same adversity. Prints its port, serves /_stats.
import http from 'node:http';
import crypto from 'node:crypto';
import zlib from 'node:zlib';

const fault = {
  lose: 0,        // every k-th accepted create: response lost, connection cut
  stall: 0,       // every k-th accepted create: response never sent
  err_after: 0,   // every k-th accepted create: HTTP 500 although accepted
  err_before: 0,  // every k-th create attempt: HTTP 503, not accepted
  err_read: 0,    // every k-th prediction or list read: HTTP 503
  cut_output: 0,  // every k-th file: first download is truncated
  rate: 0,        // creates per second before HTTP 429
  lag_ms: 200,    // delay before a new prediction appears in the list
  rtt_ms: 60,     // delay between acting on a request and its response arriving
  base_ms: 300, spread_ms: 900, // run time, fixed by the prompt
  page: 100,      // predictions per list page
  expire: 0,      // 1: output files are already gone
  ...JSON.parse(process.argv[2] ?? '{}'),
};
const hit = (k, n) => k > 0 && n % k === 0;
const digest = (s) => crypto.createHash('sha256').update(s).digest();

const predictions = [];
const byId = new Map();
const stats = { attempts: 0, http: 0, reads: 0, limited: 0, tokenLeaks: 0, unauthorized: 0 };
const downloads = new Map();
let bucket = { second: 0, used: 0 };

function chunk(type, data) {
  const body = Buffer.concat([Buffer.from(type), data]);
  const out = Buffer.alloc(body.length + 8);
  out.writeUInt32BE(data.length, 0);
  body.copy(out, 4);
  out.writeUInt32BE(zlib.crc32(body), body.length + 4);
  return out;
}
/** A valid 128x128 noise PNG that carries the request it answers. */
function png(p) {
  const side = 128, raw = Buffer.alloc(side * (side * 3 + 1));
  for (let i = 0; i < raw.length; i += 32) digest(`${p.id}:${i}`).copy(raw, i);
  for (let y = 0; y < side; y++) raw[y * (side * 3 + 1)] = 0;
  const head = Buffer.alloc(13);
  head.writeUInt32BE(side, 0); head.writeUInt32BE(side, 4); head[8] = 8; head[9] = 2;
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk('IHDR', head),
    chunk('tEXt', Buffer.from('job\0' + JSON.stringify({ id: p.id, model: p.model, input: p.input }))),
    chunk('IDAT', zlib.deflateSync(raw, { level: 1 })),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

function view(p) {
  const now = Date.now(), end = p.createdMs + p.runMs, done = now >= end;
  const bad = String(p.input.prompt).includes('FAIL');
  return {
    id: p.id, model: p.model, version: p.version, input: p.input, source: 'api', data_removed: false,
    created_at: new Date(p.createdMs).toISOString(),
    status: !done ? 'processing' : bad ? 'failed' : 'succeeded',
    error: done && bad ? 'NSFW content detected' : null,
    output: done && !bad ? [`${base}/files/${p.id}/0.png`] : null,
    urls: { get: `${base}/v1/predictions/${p.id}`, cancel: `${base}/v1/predictions/${p.id}/cancel` },
  };
}

let base;
const server = http.createServer((req, res) => {
  const parts = [];
  req.on('data', (d) => parts.push(d));
  req.on('end', () => handle(req, res, Buffer.concat(parts).toString()));
});
server.keepAliveTimeout = 65000;

function send(res, status, body, headers = {}) {
  const text = JSON.stringify(body);
  setTimeout(() => {
    res.writeHead(status, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(text), ...headers });
    res.end(text);
  }, fault.rtt_ms);
}

function handle(req, res, body) {
  const url = new URL(req.url, base);
  if (url.pathname === '/_stats')
    return send(res, 200, { ...stats, predictions: predictions.map(({ id, model, input }) => ({ id, model, input })) });
  stats.http++;

  const file = url.pathname.match(/^\/files\/(\w+)\/0\.png$/);
  if (file) {
    if (req.headers.authorization) stats.tokenLeaks++;
    const p = byId.get(file[1]);
    if (!p || fault.expire) return send(res, 404, { detail: 'gone' });
    const nth = (downloads.get(p.id) ?? 0) + 1;
    downloads.set(p.id, nth);
    const bytes = png(p);
    return setTimeout(() => {
      res.writeHead(200, { 'content-type': 'image/png', 'content-length': bytes.length });
      if (nth === 1 && hit(fault.cut_output, p.ordinal)) res.write(bytes.subarray(0, bytes.length >> 1), () => res.destroy());
      else res.end(bytes);
    }, fault.rtt_ms);
  }

  if (req.headers.authorization !== 'Bearer test-token') { stats.unauthorized++; return send(res, 401, { detail: 'Unauthenticated' }); }

  if (req.method === 'GET') {
    if (hit(fault.err_read, ++stats.reads)) return send(res, 503, { detail: 'unavailable' });
    if (url.pathname === '/v1/predictions') {
      const from = Number(url.searchParams.get('cursor') ?? 0);
      const listed = predictions.filter((p) => Date.now() - p.createdMs >= fault.lag_ms).reverse();
      return send(res, 200, {
        previous: null,
        next: from + fault.page < listed.length ? `${base}/v1/predictions?cursor=${from + fault.page}` : null,
        results: listed.slice(from, from + fault.page).map(view),
      });
    }
    const p = byId.get(url.pathname.split('/')[3]);
    return p ? send(res, 200, view(p)) : send(res, 404, { detail: 'not found' });
  }

  stats.attempts++;
  if (fault.rate) {
    const second = Math.floor(Date.now() / 1000);
    if (bucket.second !== second) bucket = { second, used: 0 };
    if (++bucket.used > fault.rate) { stats.limited++; return send(res, 429, { detail: 'throttled' }, { 'retry-after': '1' }); }
  }
  if (hit(fault.err_before, stats.attempts)) return send(res, 503, { detail: 'unavailable' });

  const official = url.pathname.match(/^\/v1\/models\/([^/]+\/[^/]+)\/predictions$/);
  const request = JSON.parse(body);
  if (!request.input?.prompt) return send(res, 422, { detail: 'prompt is required' });
  const ordinal = predictions.length + 1;
  const p = {
    id: digest(`prediction ${ordinal}`).toString('hex').slice(0, 26), ordinal,
    model: official?.[1] ?? 'pinned/model', version: request.version ?? 'hidden', input: request.input,
    createdMs: Date.now(), runMs: fault.base_ms + (digest(String(request.input.prompt)).readUInt16BE(0) % fault.spread_ms),
  };
  predictions.push(p);
  byId.set(p.id, p);

  if (req.headers['x-other-user']) return res.end(JSON.stringify(view(p))); // the harness's own traffic meets no faults
  if (hit(fault.lose, ordinal)) return setTimeout(() => req.socket.destroy(), fault.rtt_ms);
  if (hit(fault.stall, ordinal)) return;
  if (hit(fault.err_after, ordinal)) return send(res, 500, { detail: 'internal error' });
  const wait = req.headers.prefer?.match(/^wait(?:=(\d+))?$/);
  if (!wait) return send(res, 201, view(p));
  setTimeout(() => send(res, 201, view(p)), Math.min(p.runMs + 1, Number(wait[1] ?? 60) * 1000));
}

server.listen(0, '127.0.0.1', () => {
  base = `http://127.0.0.1:${server.address().port}`;
  console.log(server.address().port);
});
