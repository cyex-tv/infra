// cdn.cyex.tv: on-the-fly resizing of emote, badge and paint pictures (platform ADR 0037).
//
// `GET /emotes/<sha256>/2x.webp?w=48&format=auto` answers the picture 48 px wide (never wider
// than its largest file), as WebP or AVIF, cached at the edge for a year under one key per
// picture, width and format. Requests without a query pass through untouched, so everything that
// works today keeps working; a query this Worker can't take is refused with a plain 400. When no
// size can be made, the answer is the file that was named, as it is.
//
// Resizing is Cloudflare Images (transformations through `fetch` with `cf.image`); the original
// comes from the CDN origin (tv-cdn through the tunnel), never from a URL a client names.

import { IMMUTABLE, plan } from './plan.js';

/** Our CDN host. A variable (`CDN_HOST`) only so a staging zone can reuse the Worker. */
const DEFAULT_HOST = 'cdn.cyex.tv';

/** WebP and AVIF quality, as the worker's own files use (ADR 0012: WebP 90). */
const QUALITY = 85;

function text(status, message, cache) {
  return new Response(`${status} ${message}\n`, {
    status,
    headers: {
      'content-type': 'text/plain; charset=utf-8',
      'cache-control': cache,
      'access-control-allow-origin': '*',
      'x-content-type-options': 'nosniff',
    },
  });
}

/** A refusal never changes for the same URL, but keep it short in case the rules widen. */
const refuse = (status, message) => text(status, message, 'public, max-age=300');
const gone = () => text(404, 'not found', 'public, max-age=60');

function picture(from, step, cache) {
  const headers = new Headers({
    'content-type': from.headers.get('content-type') ?? `image/${step.format}`,
    'cache-control': cache,
    'access-control-allow-origin': '*',
    'x-content-type-options': 'nosniff',
  });
  // `format=auto` picks by `Accept`: browsers and other caches must keep the two apart. The
  // edge cache already does (the resolved format is in its key).
  if (step.varyAccept) headers.set('vary', 'Accept');
  return new Response(from.body, { status: 200, headers });
}

/**
 * The file that was named, as it is: the month's transformations are used up, the resizer failed,
 * or the picture lacks the file sizes are made from. Kept for minutes, so sizes come back soon.
 */
async function unresized(step, method) {
  const file = await fetch(step.file, { method });
  if (file.status === 404 || file.status === 410) return gone();
  if (!file.ok) return text(502, 'resize failed', 'no-store');
  return picture(file, step, 'public, max-age=300');
}

export default {
  /**
   * @param {Request} request
   * @param {{ CDN_HOST?: string }} env
   * @param {{ waitUntil(p: Promise<unknown>): void }} ctx
   */
  async fetch(request, env, ctx) {
    const host = env.CDN_HOST || DEFAULT_HOST;
    const step = plan(request.url, request.method, (name) => request.headers.get(name), host);
    if (step.action === 'pass') return fetch(request);
    if (step.action === 'refuse') return refuse(step.status, step.message);

    const cache = caches.default;
    const key = new Request(step.cacheKey, { method: 'GET' });
    const hit = await cache.match(key);
    if (hit) {
      // A takedown deletes the original and purges its URL, not the variants made from it (their
      // keys differ). So a variant is served only while its original still is: a HEAD that the
      // edge answers from its own cache for every live file.
      const original = await fetch(step.origin, { method: 'HEAD' });
      if (original.status === 404 || original.status === 410) {
        ctx.waitUntil(cache.delete(key));
        return gone();
      }
      return request.method === 'HEAD' ? new Response(null, hit) : hit;
    }

    const image = { fit: 'scale-down', width: step.width, format: step.format, quality: QUALITY, anim: !step.still, metadata: 'none' };
    const made = await fetch(step.origin, { cf: { image } });
    if (!made.ok) return unresized(step, request.method);
    const response = picture(made, step, IMMUTABLE);
    ctx.waitUntil(cache.put(key, response.clone()));
    return request.method === 'HEAD' ? new Response(null, response) : response;
  },
};
