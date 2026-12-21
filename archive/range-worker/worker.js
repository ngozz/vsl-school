// Media Worker for the CDN host.
//
// Everything under the assets directory (../data) is served by Workers static
// assets, which is free and unlimited, but static assets ignore HTTP Range:
// a `Range: bytes=…` request always gets the whole file as a 200. That is fine
// for downloads, but AVPlayer (iOS) and Safari refuse to stream a video
// without 206 responses, and seeking a long video means re-downloading it from
// byte 0.
//
// So one extra path runs this script (`run_worker_first: ["/stream/*"]`):
//
//   /videos/X.mp4         → static asset, 200 only (downloads; free)
//   /stream/videos/X.mp4  → same bytes, with Range/206 support (playback)
//
// Only /stream/* counts as a Worker request (Free plan: 100k/day; over the
// limit those requests fail and the app falls back to /videos/). The script
// never buffers a file: it streams the asset through and drops the bytes
// outside the requested range, so CPU time stays tiny.

const STREAM_PREFIX = '/stream';

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!url.pathname.startsWith(STREAM_PREFIX + '/')) {
      return env.ASSETS.fetch(request);
    }
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response('Method Not Allowed', {
        status: 405,
        headers: { Allow: 'GET, HEAD' },
      });
    }

    const assetUrl = new URL(url.pathname.slice(STREAM_PREFIX.length), url.origin);
    // A fresh GET without Range: the asset pipeline returns the full file.
    const asset = await env.ASSETS.fetch(new Request(assetUrl, { method: 'GET' }));
    const size = Number(asset.headers.get('Content-Length'));
    if (!asset.ok || !asset.body || !Number.isFinite(size) || size <= 0) {
      return asset; // 404s etc. pass through; unknown size → plain 200
    }

    const headers = new Headers();
    for (const h of ['Content-Type', 'ETag', 'Last-Modified', 'Cache-Control']) {
      const v = asset.headers.get(h);
      if (v) headers.set(h, v);
    }
    headers.set('Accept-Ranges', 'bytes');

    const range = parseRange(request.headers.get('Range'), size);
    const ifRange = request.headers.get('If-Range');
    const etag = asset.headers.get('ETag');
    // If-Range with a stale validator → the client must get the whole file.
    const honour = range !== null && (!ifRange || ifRange === etag);

    if (range === 'unsatisfiable') {
      asset.body.cancel();
      headers.set('Content-Range', `bytes */${size}`);
      return new Response(null, { status: 416, headers });
    }

    if (!honour) {
      headers.set('Content-Length', String(size));
      if (request.method === 'HEAD') {
        asset.body.cancel();
        return new Response(null, { status: 200, headers });
      }
      return new Response(asset.body, { status: 200, headers });
    }

    const { start, end } = range;
    const length = end - start + 1;
    headers.set('Content-Range', `bytes ${start}-${end}/${size}`);
    headers.set('Content-Length', String(length));
    if (request.method === 'HEAD') {
      asset.body.cancel();
      return new Response(null, { status: 206, headers });
    }
    return new Response(rangeBody(asset.body, start, end, size), {
      status: 206,
      headers,
    });
  },
};

/**
 * Body for bytes [start, end] (inclusive) of a [size]-byte [body], streamed,
 * never buffered. On Workers a FixedLengthStream makes the runtime send a
 * real Content-Length (AVPlayer wants it); locally a TransformStream stands
 * in.
 */
function rangeBody(body, start, end, size) {
  const { readable, writable } =
    typeof FixedLengthStream === 'function'
      ? new FixedLengthStream(end - start + 1)
      : new TransformStream();
  pump(body, writable, start, end, size).catch(() => {});
  return readable;
}

/**
 * JS only walks the chunks up to [start] and writes the partial first chunk.
 * When the range runs to the end of the file (AVPlayer's usual `bytes=X-`),
 * the rest goes through the runtime's native pipe, so CPU time doesn't grow
 * with the bytes delivered. Bounded ranges are sliced chunk by chunk.
 */
async function pump(body, writable, start, end, size) {
  const reader = body.getReader();
  const writer = writable.getWriter();
  let pos = 0; // absolute offset of the next chunk
  let handedOff = false;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunkStart = pos;
      pos += value.byteLength;
      if (pos <= start) continue; // entirely before the range
      const from = Math.max(0, start - chunkStart);
      const to = Math.min(value.byteLength, end + 1 - chunkStart);
      if (to > from) await writer.write(value.subarray(from, to));
      if (pos > end) {
        await reader.cancel();
        break;
      }
      if (end === size - 1) {
        reader.releaseLock();
        writer.releaseLock();
        handedOff = true;
        await body.pipeTo(writable);
        return;
      }
    }
    await writer.close();
  } catch (e) {
    if (!handedOff) {
      writer.abort(e).catch(() => {});
      reader.cancel(e).catch(() => {});
    }
  }
}

/**
 * Parses a single-range `Range` header against [size].
 * Returns {start, end} (inclusive), 'unsatisfiable', or null when the header
 * is absent, malformed or asks for several ranges (then a 200 is correct).
 */
export function parseRange(header, size) {
  if (!header) return null;
  const m = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!m) return null;
  const [, a, b] = m;
  if (a === '' && b === '') return null;
  let start;
  let end;
  if (a === '') {
    // Suffix range: the last N bytes.
    const n = Number(b);
    if (n === 0) return 'unsatisfiable';
    start = Math.max(0, size - n);
    end = size - 1;
  } else {
    start = Number(a);
    end = b === '' ? size - 1 : Math.min(Number(b), size - 1);
    if (b !== '' && Number(b) < start) return null; // invalid → ignore
  }
  if (start >= size) return 'unsatisfiable';
  return { start, end };
}

