import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { afterEach, beforeEach, mock, test } from 'node:test';
import worker from '../src/index.js';

const read = (name) => readFileSync(new URL(`../${name}`, import.meta.url), 'utf8');
const MINUTE = 60_000;
const T = Date.parse('2027-01-02T12:01:00.000Z');
const real = { fetch: globalThis.fetch, error: console.error };

/** D1 on sqlite: a batch is one transaction. `down` makes every call fail. */
function d1() {
  const sqlite = new DatabaseSync(':memory:');
  sqlite.exec(read('schema.sql'));
  const run = ({ sql, args }) => {
    const named = Object.fromEntries([...sql.matchAll(/\?(\d+)/g)].map(([, n]) => [`p${n}`, args[n - 1]]));
    const statement = sqlite.prepare(sql.replace(/\?(\d+)/g, ':p$1'));
    return { results: Object.keys(named).length ? statement.all(named) : statement.all() };
  };
  const db = {
    sqlite,
    calls: 0,
    down: false,
    prepare: (sql) => ({ sql, args: [], bind: (...args) => ({ sql, args }) }),
    async batch(statements) {
      db.calls++;
      if (db.down) throw new Error('D1_ERROR: daily limit');
      sqlite.exec('BEGIN');
      const results = statements.map(run);
      sqlite.exec('COMMIT');
      return results;
    },
  };
  return db;
}

let kept;
let env;

beforeEach(() => {
  mock.timers.enable({ apis: ['Date'], now: T });
  kept = new Map();
  globalThis.caches = {
    default: {
      match: async (request) => kept.get(request.url)?.clone(),
      put: async (request, response) => void kept.set(request.url, response),
    },
  };
  globalThis.fetch = async (url) => ({ status: url.endsWith('/v1/events') ? 101 : 200, headers: new Headers(), body: null });
  console.error = () => {};
  env = { DB: d1() };
});

afterEach(() => {
  mock.timers.reset();
  globalThis.fetch = real.fetch;
  console.error = real.error;
  delete globalThis.caches;
});

async function get(path, method = 'GET') {
  const waiting = [];
  const response = await worker.fetch(new Request(`https://status.cyex.tv${path}`, { method }), env, {
    waitUntil: (p) => waiting.push(p),
  });
  await Promise.all(waiting);
  return response;
}

const cron = (at = T) => worker.scheduled({ scheduledTime: at }, env);
const heading = (html) => /<h1>(.*?)<\/h1>/.exec(html)[1];

test('a cron run checks and records, and the page shows it', async () => {
  await cron();
  const page = await get('/');
  assert.equal(page.status, 200);
  assert.equal(page.headers.get('content-type'), 'text/html; charset=utf-8');
  assert.equal(heading(await page.text()), 'All services are up');
});

test('the run counts for the minute it was meant for, not the one it ends in', async () => {
  mock.timers.setTime(T + 90_000);
  await cron(T);
  assert.equal((await (await get('/api/status.json')).json()).updatedAt, new Date(T).toISOString());
});

test('a cron run that cannot record tries once more, then fails loudly', async () => {
  env.DB.down = true;
  await assert.rejects(cron());
  assert.equal(env.DB.calls, 2);
});

test('a write that fails once, before or after it was stored, is counted once', async () => {
  for (const stored of [false, true]) {
    env = { DB: d1() };
    const batch = env.DB.batch;
    let failed = false;
    env.DB.batch = async (statements) => {
      if (failed) return batch(statements);
      failed = true;
      if (stored) await batch(statements);
      throw new Error('D1_ERROR: connection lost');
    };
    await cron();
    const rows = env.DB.sqlite.prepare('SELECT ok, slow, down FROM days').all().map((row) => ({ ...row }));
    assert.deepEqual(rows, Array(4).fill({ ok: 1, slow: 0, down: 0 }), `stored: ${stored}`);
  }
});

test('a page view or JSON request reads exactly one row', async () => {
  await cron(T - 24 * 60 * MINUTE);
  await cron();
  const batch = env.DB.batch;
  for (const path of ['/', '/api/status.json']) {
    const seen = [];
    env.DB.batch = async (statements) => {
      const results = await batch(statements);
      seen.push(...statements.map((s, i) => ({ sql: s.sql, rows: results[i].results.length })));
      return results;
    };
    await get(path);
    assert.deepEqual(seen, [{ sql: 'SELECT data FROM snapshot WHERE id = 1', rows: 1 }], path);
  }
  const plan = env.DB.sqlite.prepare('EXPLAIN QUERY PLAN SELECT data FROM snapshot WHERE id = 1').all();
  assert.match(plan[0].detail, /^SEARCH snapshot USING INTEGER PRIMARY KEY/);
});

test('the JSON is open to other sites and holds no more than the status', async () => {
  await cron();
  const response = await get('/api/status.json');
  assert.equal(response.headers.get('access-control-allow-origin'), '*');
  assert.equal(response.headers.get('content-type'), 'application/json; charset=utf-8');
  assert.deepEqual(Object.keys(await response.json()), ['updatedAt', 'stale', 'services', 'incidents']);
});

test('headers: cached 30 s, strict policy for exactly the page style, no cookie', async () => {
  await cron();
  for (const path of ['/', '/api/status.json']) {
    const { headers } = await get(path);
    assert.equal(headers.get('cache-control'), 'public, max-age=30');
    assert.equal(headers.get('x-content-type-options'), 'nosniff');
    assert.equal(headers.get('set-cookie'), null);
  }
  const page = await get('/');
  const css = /<style>([\s\S]*?)<\/style>/.exec(await page.text())[1];
  const policy = page.headers.get('content-security-policy');
  assert.match(policy, /default-src 'none'/);
  assert.match(policy, /frame-ancestors 'none'/);
  assert.ok(policy.includes(`style-src 'sha256-${createHash('sha256').update(css).digest('base64')}';`));
  assert.doesNotMatch(policy, /unsafe|script-src|\*/);
});

test('visits within the cache time do not reach D1, whatever the query', async () => {
  await cron();
  const before = env.DB.calls;
  await get('/');
  await get('/?a=1');
  await get('/?b=2');
  await get('/', 'HEAD');
  assert.equal(env.DB.calls, before + 1);
  await get('/api/status.json');
  await get('/api/status.json?x');
  assert.equal(env.DB.calls, before + 2);
});

test('only GET and HEAD, and only the two paths; the rest never touches D1', async () => {
  for (const method of ['POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS']) {
    for (const path of ['/', '/api/status.json']) {
      const response = await get(path, method);
      assert.equal(response.status, 405, `${method} ${path}`);
      assert.equal(response.headers.get('allow'), 'GET, HEAD');
      assert.equal(response.headers.get('access-control-allow-origin'), null);
    }
  }
  for (const path of ['/x', '/api/status.json/', '/constructor', '/__proto__', '/notes.json', '/api']) {
    assert.equal((await get(path)).status, 404, path);
  }
  assert.equal(env.DB.calls, 0);
  const head = await get('/', 'HEAD');
  assert.equal(await head.text(), '');
});

test('when D1 fails the answer is a 503 that claims nothing, kept so D1 is not hammered', async () => {
  await cron();
  env.DB.down = true;
  const page = await get('/');
  assert.equal(page.status, 503);
  assert.equal(heading(await page.text()), 'No data yet');
  const json = await get('/api/status.json');
  assert.equal(json.status, 503);
  const status = await json.json();
  assert.equal(status.stale, true);
  assert.ok(status.services.every((s) => s.state === 'unknown'));
  const before = env.DB.calls;
  await get('/');
  assert.equal(env.DB.calls, before);
});

test('when the checks stop, the page says so instead of all good', async () => {
  await cron();
  mock.timers.setTime(T + 6 * MINUTE);
  const html = await (await get('/')).text();
  assert.equal(heading(html), 'No fresh data');
  assert.doesNotMatch(html, /All services are up/);
});

test('text from the database is escaped on the page', async () => {
  env.DB.sqlite.prepare("INSERT INTO incidents VALUES (?, ?, NULL, 'down')").run('<script>x</script>', T / MINUTE);
  await cron();
  const html = await (await get('/')).text();
  assert.doesNotMatch(html, /<script/);
  assert.match(html, /&lt;script&gt;/);
});

test('deployed every minute on status.cyex.tv only, with no account in the file', () => {
  const toml = read('wrangler.toml');
  assert.match(toml, /^crons = \["\* \* \* \* \*"\]$/m);
  assert.match(toml, /^workers_dev = false$/m);
  assert.match(toml, /^routes = \[\{ pattern = "status\.cyex\.tv", custom_domain = true \}\]$/m);
  assert.doesNotMatch(toml, /^\s*(account_id|api_token)/m);
});
