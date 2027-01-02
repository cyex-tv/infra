// What is checked each minute, and how one answer counts. Nothing is kept of an answer but its
// status code and how long it took.

export const SERVICES = Object.freeze([
  Object.freeze({ id: 'website', name: 'Website' }),
  Object.freeze({ id: 'api', name: 'API' }),
  Object.freeze({ id: 'events', name: 'Event API' }),
  Object.freeze({ id: 'cdn', name: 'CDN' }),
]);

export const TIMEOUT_MS = 10_000;
export const SLOW_MS = 3_000;
const MAX_REDIRECTS = 2;

// A name no file has, as the server's own monitoring uses: our Caddy answers it 404 with
// `no-store`, so no kept copy hides an outage.
const DEFAULT_CDN_FILE = 'https://cdn.cyex.tv/emotes/health-probe';

const ok = ({ status }) => status >= 200 && status < 300;

// The tunnel answers 404 too when it has no route to the CDN; only Caddy's carries these
// (infra cdn/Caddyfile).
const cdnFile = ({ status, headers }) =>
  status === 200 ||
  (status === 404 && headers.get('access-control-allow-origin') === '*' && headers.get('x-content-type-options') === 'nosniff');

export function targets(env = {}) {
  return [
    { id: 'website', url: 'https://cyex.tv/', good: ok },
    // /health stays 200 without the database; /health/ready asks it and says 503.
    { id: 'api', url: 'https://api.cyex.tv/health/ready', good: ok },
    // The events service's /health isn't in the tunnel; only its socket is. 101 is the upgrade, and
    // 429 is the service itself saying this address connects too often.
    { id: 'events', url: 'https://api.cyex.tv/v1/events', headers: { upgrade: 'websocket' }, good: ({ status }) => status === 101 || status === 429 },
    { id: 'cdn', url: env.CDN_CHECK_URL || DEFAULT_CDN_FILE, good: cdnFile },
  ];
}

/** Gives back what an answer holds open: the body is never read, a socket is closed at once. */
function discard(response) {
  if (response.webSocket) {
    response.webSocket.accept();
    response.webSocket.close(1000);
  }
  response.body?.cancel().catch(() => {});
}

async function attempt(target, signal) {
  let url = new URL(target.url);
  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    const response = await fetch(url.href, {
      method: 'GET',
      headers: { 'user-agent': 'cyex.tv status check', ...target.headers },
      redirect: 'manual',
      cache: 'no-store',
      signal,
    });
    discard(response);
    const location = response.status >= 300 && response.status < 400 ? response.headers.get('location') : null;
    if (!location) return target.good(response);
    const next = new URL(location, url);
    if (next.host !== url.host || next.protocol !== url.protocol) return false;
    url = next;
  }
  return false;
}

/** One try, cut off after the timeout: whether it answered well, and how long that took. */
async function timed(target, now) {
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), TIMEOUT_MS);
  const started = now();
  try {
    const good = await attempt(target, abort.signal);
    return { good, ms: now() - started };
  } catch {
    return { good: false, ms: now() - started };
  } finally {
    clearTimeout(timer);
  }
}

/** `down` only after a second try has failed too; `slow` when the good answer took over 3 s. */
export async function check(target, now = Date.now) {
  let result = await timed(target, now);
  if (!result.good) result = await timed(target, now);
  const state = !result.good ? 'down' : result.ms > SLOW_MS ? 'slow' : 'up';
  return { id: target.id, state };
}

export const runChecks = (env, now = Date.now) => Promise.all(targets(env).map((t) => check(t, now)));
