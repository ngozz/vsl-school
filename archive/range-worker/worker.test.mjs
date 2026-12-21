// Local test of worker.js with a fake ASSETS binding backed by data/videos.
// Run: node cdn/worker.test.mjs   (Node 18+; no wrangler needed)
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import worker, { parseRange } from './worker.js';

const dataDir = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'data');
const videos = join(dataDir, 'videos');
const sample =
  process.env.SAMPLE ?? readdirSync(videos).find((f) => f.endsWith('.mp4'));
const bytes = readFileSync(join(videos, sample));
const size = bytes.length;

// Mimics Workers static assets: full file, 200, chunked into 64 KiB pieces,
// Range ignored.
const env = {
  ASSETS: {
    async fetch(req) {
      const path = decodeURIComponent(new URL(req.url).pathname);
      let buf;
      try {
        buf = readFileSync(join(dataDir, path));
      } catch {
        return new Response('Not Found', { status: 404 });
      }
      let off = 0;
      const body = new ReadableStream({
        pull(c) {
          if (off >= buf.length) return c.close();
          c.enqueue(new Uint8Array(buf.subarray(off, off + 65536)));
          off += 65536;
        },
      });
      return new Response(body, {
        status: 200,
        headers: {
          'Content-Type': 'video/mp4',
          'Content-Length': String(buf.length),
          ETag: '"abc"',
        },
      });
    },
  },
};

const get = (path, headers = {}, method = 'GET') =>
  worker.fetch(new Request('https://cdn.test' + path, { method, headers }), env);
const body = async (res) => Buffer.from(await res.arrayBuffer());

// parseRange
assert.deepEqual(parseRange('bytes=0-1', 10), { start: 0, end: 1 });
assert.deepEqual(parseRange('bytes=5-', 10), { start: 5, end: 9 });
assert.deepEqual(parseRange('bytes=-3', 10), { start: 7, end: 9 });
assert.deepEqual(parseRange('bytes=8-100', 10), { start: 8, end: 9 });
assert.equal(parseRange('bytes=10-', 10), 'unsatisfiable');
assert.equal(parseRange('bytes=-0', 10), 'unsatisfiable');
assert.equal(parseRange('bytes=0-1,4-5', 10), null);
assert.equal(parseRange('bytes=5-2', 10), null);
assert.equal(parseRange('items=0-1', 10), null);
assert.equal(parseRange(null, 10), null);

const p = `/stream/videos/${sample}`;

// No Range → full 200 with Accept-Ranges.
let r = await get(p);
assert.equal(r.status, 200);
assert.equal(r.headers.get('Accept-Ranges'), 'bytes');
assert.equal(r.headers.get('Content-Length'), String(size));
assert.ok((await body(r)).equals(bytes));

// AVPlayer's probe.
r = await get(p, { Range: 'bytes=0-1' });
assert.equal(r.status, 206);
assert.equal(r.headers.get('Content-Range'), `bytes 0-1/${size}`);
assert.ok((await body(r)).equals(bytes.subarray(0, 2)));

// Ranges crossing chunk boundaries, and the tail.
for (const [s, e] of [[65530, 65545], [1, 200000], [size - 10, size - 1]]) {
  const end = Math.min(e, size - 1);
  if (s >= size) continue;
  r = await get(p, { Range: `bytes=${s}-${e}` });
  assert.equal(r.status, 206);
  assert.equal(r.headers.get('Content-Length'), String(end - s + 1));
  assert.ok((await body(r)).equals(bytes.subarray(s, end + 1)), `range ${s}-${e}`);
}
r = await get(p, { Range: 'bytes=-5' });
assert.ok((await body(r)).equals(bytes.subarray(size - 5)));

// Unsatisfiable, stale If-Range, HEAD, 404, non-stream path untouched.
r = await get(p, { Range: `bytes=${size}-` });
assert.equal(r.status, 416);
assert.equal(r.headers.get('Content-Range'), `bytes */${size}`);
r = await get(p, { Range: 'bytes=0-1', 'If-Range': '"old"' });
assert.equal(r.status, 200);
r = await get(p, { Range: 'bytes=0-1' }, 'HEAD');
assert.equal(r.status, 206);
assert.equal((await body(r)).length, 0);
r = await get('/stream/videos/nope.mp4');
assert.equal(r.status, 404);
r = await get(`/videos/${sample}`, { Range: 'bytes=0-1' });
assert.equal(r.status, 200); // plain asset path keeps static behaviour
r = await get(p, {}, 'POST');
assert.equal(r.status, 405);

console.log(`worker.js OK (${sample}, ${size} bytes)`);
