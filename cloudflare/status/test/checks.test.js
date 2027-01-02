import assert from 'node:assert/strict';
import { afterEach, mock, test } from 'node:test';
import { check, runChecks, SERVICES, SLOW_MS, targets, TIMEOUT_MS } from '../src/checks.js';

const realFetch = globalThis.fetch;
afterEach(() => {
  globalThis.fetch = realFetch;
  mock.timers.reset();
});

let clock = 0;
const now = () => clock;

const answer = (status, headers = {}, extra = {}) => ({ status, headers: new Headers(headers), body: null, ...extra });

/** Answers in turn: a status, a response, an Error, or a function of (url, init). The last repeats. */
function fakeFetch(...steps) {
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    let step = steps.length > 1 ? steps.shift() : steps[0];
    if (typeof step === 'function') step = await step(url, init);
    if (step instanceof Error) throw step;
    return typeof step === 'number' ? answer(step) : step;
  };
  return calls;
}

const target = (id, env) => targets(env).find((t) => t.id === id);
const redirect = (location, status = 302) => answer(status, { location });
const after = (ms, status) => () => {
  clock += ms;
  return status;
};
const hang = (url, { signal }) =>
  new Promise((_, reject) => signal.addEventListener('abort', () => reject(new Error('aborted'))));
const settle = () => new Promise((resolve) => setImmediate(resolve));

test('checks the four services over https, and the picture address can be set', () => {
  assert.deepEqual(targets().map((t) => t.id), SERVICES.map((s) => s.id));
  assert.deepEqual(targets().map((t) => new URL(t.url).origin), [
    'https://cyex.tv',
    'https://api.cyex.tv',
    'https://api.cyex.tv',
    'https://cdn.cyex.tv',
  ]);
  assert.equal(target('cdn', { CDN_CHECK_URL: 'https://cdn.cyex.tv/x' }).url, 'https://cdn.cyex.tv/x');
});

test('asks with GET, follows nothing by itself and sends nothing of anyone', async () => {
  const calls = fakeFetch(200);
  for (const t of targets()) await check(t, now);
  assert.ok(calls.length >= 4);
  for (const { init } of calls) {
    assert.equal(init.method, 'GET');
    assert.equal(init.redirect, 'manual');
    assert.equal(init.body, undefined);
    const names = Object.keys(init.headers).map((n) => n.toLowerCase());
    assert.deepEqual(names.filter((n) => n !== 'user-agent' && n !== 'upgrade'), []);
  }
});

test('which answers count as up, per service', async () => {
  const table = {
    website: { up: [200, 204], down: [404, 500, 502, 530] },
    api: { up: [200], down: [401, 404, 429, 503] },
    events: { up: [101, 429], down: [200, 404, 502, 530] },
    cdn: { up: [200], down: [403, 404, 500, 502, 530] },
  };
  for (const [id, { up, down }] of Object.entries(table)) {
    for (const [state, statuses] of [['up', up], ['down', down]]) {
      for (const status of statuses) {
        fakeFetch(status);
        assert.deepEqual(await check(target(id), now), { id, state }, `${id} ${status}`);
      }
    }
  }
});

test('a CDN 404 counts only with the headers our own server puts on it', async () => {
  const cors = { 'access-control-allow-origin': '*' };
  const nosniff = { 'x-content-type-options': 'nosniff' };
  fakeFetch(answer(404, { ...cors, ...nosniff }));
  assert.equal((await check(target('cdn'), now)).state, 'up');
  for (const headers of [{}, cors, nosniff, { ...cors, 'x-content-type-options': 'other' }]) {
    fakeFetch(answer(404, headers));
    assert.equal((await check(target('cdn'), now)).state, 'down', JSON.stringify(headers));
  }
});

test('the API is down when it cannot reach its database, though its process answers', async () => {
  const calls = fakeFetch((url) => (url.endsWith('/health/ready') ? 503 : 200));
  assert.equal((await check(target('api'), now)).state, 'down');
  assert.deepEqual([...new Set(calls.map((c) => c.url))], ['https://api.cyex.tv/health/ready']);
});

test('one failure is tried again; only two make it down', async () => {
  for (const first of [500, new Error('connection reset')]) {
    const calls = fakeFetch(first, 200);
    assert.equal((await check(target('api'), now)).state, 'up');
    assert.equal(calls.length, 2);
  }
  const calls = fakeFetch(500);
  assert.equal((await check(target('api'), now)).state, 'down');
  assert.equal(calls.length, 2);
});

test('slow only above 3 s, measured on the try that answered', async () => {
  fakeFetch(after(SLOW_MS, 200));
  assert.equal((await check(target('api'), now)).state, 'up');
  fakeFetch(after(SLOW_MS + 1, 200));
  assert.equal((await check(target('api'), now)).state, 'slow');
  fakeFetch(after(9000, 500), after(10, 200));
  assert.equal((await check(target('api'), now)).state, 'up');
});

test('a try is cut off after 10 s, then tried once more', async () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  const calls = fakeFetch(hang);
  let result;
  check(target('api'), now).then((r) => (result = r));
  await settle();
  mock.timers.tick(TIMEOUT_MS - 1);
  await settle();
  assert.equal(calls.length, 1);
  mock.timers.tick(1);
  await settle();
  assert.equal(calls.length, 2);
  assert.equal(result, undefined);
  mock.timers.tick(TIMEOUT_MS);
  await settle();
  assert.equal(result.state, 'down');
});

test('a redirect on the same host is followed', async () => {
  const calls = fakeFetch(redirect('/en'), 200);
  assert.equal((await check(target('website'), now)).state, 'up');
  assert.deepEqual(calls.map((c) => c.url), ['https://cyex.tv/', 'https://cyex.tv/en']);
});

test('a redirect to another host or to http is never requested, and is down', async () => {
  for (const location of [
    'https://other.example/',
    '//other.example/',
    'https://www.cyex.tv/',
    'https://cyex.tv.other.example/',
    'https://cyex.tv@other.example/',
    'https://cyex.tv:8443/',
    'http://cyex.tv/',
  ]) {
    const calls = fakeFetch(redirect(location));
    assert.equal((await check(target('website'), now)).state, 'down', location);
    assert.deepEqual(calls.map((c) => c.url), ['https://cyex.tv/', 'https://cyex.tv/'], location);
  }
});

test('a redirect loop ends', async () => {
  const calls = fakeFetch(redirect('/again'));
  assert.equal((await check(target('website'), now)).state, 'down');
  assert.equal(calls.length, 6);
});

test('no body is read and an opened socket is closed at once', async () => {
  let cancelled = 0;
  const body = { cancel: async () => void cancelled++, getReader: () => assert.fail('read') };
  fakeFetch(answer(200, {}, { body }));
  await check(target('website'), now);
  assert.equal(cancelled, 1);

  const done = [];
  const webSocket = { accept: () => done.push('accept'), close: (code) => done.push(code) };
  fakeFetch(answer(101, {}, { webSocket }));
  assert.equal((await check(target('events'), now)).state, 'up');
  assert.deepEqual(done, ['accept', 1000]);
});

test('one service failing does not change the others', async () => {
  fakeFetch((url) => {
    if (url === 'https://cyex.tv/') return new Error('refused');
    return url.endsWith('/v1/events') ? 101 : 200;
  });
  assert.deepEqual(
    (await runChecks({}, now)).map((r) => r.state),
    ['down', 'up', 'up', 'up'],
  );
});
