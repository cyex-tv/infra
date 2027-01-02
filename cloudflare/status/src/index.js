// status.cyex.tv: the status of cyex.tv, from a Worker so it stays up when the server is down.
//
// A cron trigger checks each service every minute and counts the answers in D1. Visitors get a
// page (`/`) and the same as JSON (`/api/status.json`), both kept at the edge for 30 seconds so
// that visits don't reach the database.

import notes from '../notes.json' with { type: 'json' };
import { runChecks } from './checks.js';
import { renderPage } from './page.js';
import { emptyStatus, readStatus, recordChecks } from './store.js';

const CACHE = 'public, max-age=30';

const SECURITY = {
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
  'strict-transport-security': 'max-age=31536000',
};

// The page needs no script and nothing from elsewhere; its own style elements are named by hash.
async function policy(html) {
  const hashes = [];
  for (const [, css] of html.matchAll(/<style[^>]*>([\s\S]*?)<\/style>/g)) {
    const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(css));
    hashes.push(`'sha256-${btoa(String.fromCharCode(...new Uint8Array(digest)))}'`);
  }
  const style = hashes.length ? `style-src ${hashes.join(' ')}; ` : '';
  return `default-src 'none'; ${style}img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`;
}

async function page(status, code) {
  const html = renderPage(status, notes);
  return new Response(html, {
    status: code,
    headers: {
      ...SECURITY,
      'content-type': 'text/html; charset=utf-8',
      'cache-control': CACHE,
      'content-security-policy': await policy(html),
    },
  });
}

function json(status, code) {
  return new Response(JSON.stringify(status), {
    status: code,
    headers: {
      ...SECURITY,
      'content-type': 'application/json; charset=utf-8',
      'cache-control': CACHE,
      'access-control-allow-origin': '*',
    },
  });
}

const ROUTES = { '/': page, '/api/status.json': json };

function refuse(code, message, headers = {}) {
  return new Response(`${code} ${message}\n`, {
    status: code,
    headers: { ...SECURITY, 'content-type': 'text/plain; charset=utf-8', ...headers },
  });
}

export default {
  /**
   * @param {Request} request
   * @param {{ DB: D1Database }} env
   * @param {{ waitUntil(p: Promise<unknown>): void }} ctx
   */
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const answer = Object.hasOwn(ROUTES, url.pathname) ? ROUTES[url.pathname] : null;
    if (!answer) return refuse(404, 'not found');
    if (request.method !== 'GET' && request.method !== 'HEAD') return refuse(405, 'method not allowed', { allow: 'GET, HEAD' });

    // Without the query, so that made-up ones can't make each visit read the database.
    const key = new Request(`${url.origin}${url.pathname}`);
    const cache = caches.default;
    let response = await cache.match(key);
    if (!response) {
      const now = Date.now();
      try {
        response = await answer(await readStatus(env.DB, now), 200);
      } catch (error) {
        console.error('status not read', error);
        response = await answer(emptyStatus(now), 503);
      }
      ctx.waitUntil(cache.put(key, response.clone()));
    }
    return request.method === 'HEAD' ? new Response(null, response) : response;
  },

  /**
   * @param {{ scheduledTime: number }} event
   * @param {{ DB: D1Database, CDN_CHECK_URL?: string }} env
   */
  async scheduled(event, env) {
    // The minute the run was meant for, not the one it ends in: a late run can't take a later one's place.
    const results = await runChecks(env);
    try {
      await recordChecks(env.DB, event.scheduledTime, results);
    } catch (error) {
      // Once more: a minute already counted is not counted again.
      console.error('checks not recorded, trying again', error);
      await recordChecks(env.DB, event.scheduledTime, results);
    }
  },
};
