import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { renderPage, STYLE } from '../src/page.js';

const day = (d, totals = {}) => ({ day: d, ok: 1440, slow: 0, down: 0, ...totals });
const svc = (over = {}) => ({ id: 'api', name: 'API', state: 'up', days: [day('2027-01-02')], uptime: 100, ...over });
const status = (over = {}) => ({ updatedAt: '2027-01-02T12:34:00.000Z', stale: false, services: [svc()], incidents: [], ...over });
const heading = (html) => /<h1>(.*?)<\/h1>/.exec(html)[1];
const cells = (html) => [...html.matchAll(/<li class="([\w ]+)" title="([^"]*)"><span class="sr">([^<]*)<\/span>/g)];

test('says all services are up only when every one is', () => {
  assert.equal(heading(renderPage(status(), [])), 'All services are up');
  const two = (state) => status({ services: [svc(), svc({ id: 'website', name: 'Website', state })] });
  assert.equal(heading(renderPage(two('down'), [])), 'Website is down');
  assert.equal(heading(renderPage(two('slow'), [])), 'Website is slow');
  assert.equal(heading(renderPage(two('unknown'), [])), 'Not every service could be checked');
  assert.equal(heading(renderPage(two('bogus'), [])), 'Not every service could be checked');
  assert.equal(heading(renderPage(status({ services: [] }), [])), 'Not every service could be checked');
});

test('the services keep their names with a singular verb', () => {
  const events = svc({ id: 'events', name: 'Event API', state: 'down' });
  const html = renderPage(status({ services: [events], incidents: [{ service: 'events', from: '2027-01-01T10:00:00Z', to: '2027-01-01T10:05:00Z', kind: 'down' }] }), []);
  assert.equal(heading(html), 'Event API is down');
  assert.match(html, /Event API was down/);
});

test('stale data is never shown as good', () => {
  const html = renderPage(status({ stale: true }), []);
  assert.equal(heading(html), 'No fresh data');
  assert.match(html, /The last check was at 2027\/01\/02 12:34 UTC/);
  assert.doesNotMatch(html, /All services are up/);
  assert.match(html, /class="state unknown">.*?Unknown<\/p>/s);
});

test('no data yet', () => {
  const empty = svc({ state: 'unknown', uptime: null, days: [day('2027-01-02', { ok: 0 })] });
  const html = renderPage(status({ updatedAt: null, stale: true, services: [empty] }), []);
  assert.equal(heading(html), 'No data yet');
  assert.match(html, /No uptime yet/);
  assert.equal(cells(html)[0][3], '2027/01/02: no data');
});

test('each day cell has a state class and text', () => {
  const days = [
    day('2027-01-01', { ok: 1436, slow: 4 }),
    day('2027-01-02', { slow: 5 }),
    day('2027-01-03', { down: 3, slow: 1200 }),
    day('2027-01-04', { down: 1 }),
    day('2027-01-05', { down: 2 }),
  ];
  const found = cells(renderPage(status({ services: [svc({ days })] }), []));
  assert.deepEqual(found.map((c) => c[1]), ['up', 'slow', 'down', 'slow', 'slow']);
  assert.equal(found[0][3], '2027/01/01: slow 4 minutes');
  assert.equal(found[2][3], '2027/01/03: down 3 minutes, slow 1.200 minutes');
  assert.equal(found[3][3], '2027/01/04: down 1 minute');
  assert.equal(found[2][2], found[2][3]);
});

test('a partly checked day keeps its color but never looks full', () => {
  const days = [
    day('2027-01-01', { ok: 700, partial: true }),
    day('2027-01-02', { ok: 700, down: 3, partial: true }),
    day('2027-01-03', { ok: 0, partial: true }),
  ];
  const html = renderPage(status({ services: [svc({ days })] }), []);
  const found = cells(html);
  assert.deepEqual(found.map((c) => c[1]), ['up partial', 'down partial', 'unknown']);
  assert.equal(found[0][3], '2027/01/01: up, only part of the day was checked');
  assert.equal(found[1][3], '2027/01/02: down 3 minutes, only part of the day was checked');
  assert.equal(found[2][3], '2027/01/03: no data');
  assert.match(html, /class="up partial"><\/span><\/span>Only part of the day checked/);
  assert.match(STYLE, /\.days li\.partial::after[^{]*\{\s*background: repeating-linear-gradient/);
});

test('uptime uses a decimal comma and rounds down', () => {
  const up = (uptime) => renderPage(status({ services: [svc({ uptime })] }), []);
  assert.match(up(99.999), />99,99 % uptime</);
  assert.match(up(99.95), />99,95 % uptime</);
  assert.match(up(100), />100 % uptime</);
  const withDown = renderPage(status({ services: [svc({ uptime: 100, days: [day('2027-01-02', { down: 1 })] })] }), []);
  assert.match(withDown, />99,99 % uptime</);
});

test('incidents show UTC times and length, open ones as ongoing', () => {
  const html = renderPage(status({ incidents: [
    { service: 'api', from: '2027-01-02T12:00:00.000Z', to: null, kind: 'down' },
    { service: 'api', from: '2027-01-01T10:00:00.000Z', to: '2027-01-01T11:05:00.000Z', kind: 'down' },
  ] }), []);
  assert.match(html, /API is down/);
  assert.match(html, /· ongoing/);
  assert.match(html, /API was down/);
  assert.match(html, /2027\/01\/01 11:05 UTC<\/time> · 1 h 5 min/);
  assert.match(renderPage(status(), []), /No incidents in the last 90 days\./);
});

test('all text is escaped', () => {
  const bad = '<img src=x onerror="a()">\'';
  const html = renderPage(
    status({
      services: [svc({ id: bad, name: bad, state: 'down', days: [day(bad)] })],
      incidents: [{ service: bad, from: bad, to: bad, kind: bad }],
    }),
    [{ at: bad, title: bad, text: bad }],
  );
  assert.doesNotMatch(html, /<img|onerror="/);
  assert.match(html, /&lt;img src=x onerror=&quot;a\(\)&quot;&gt;&#39;/);
});

test('notes show when written, and notes.json is a list', () => {
  assert.doesNotMatch(renderPage(status(), []), /<h2>Notes/);
  const html = renderPage(status(), [{ at: '2027-01-02T09:00:00Z', title: 'Maintenance', text: 'Uploads pause.' }]);
  assert.match(html, /<h3>Maintenance<\/h3>.*2027\/01\/02 09:00 UTC.*Uploads pause\./s);
  assert.ok(Array.isArray(JSON.parse(readFileSync(new URL('../notes.json', import.meta.url), 'utf8'))));
});

test('works under a strict policy: one hashed style, no script, nothing from elsewhere', () => {
  const html = renderPage(status(), []);
  assert.deepEqual([...html.matchAll(/<style>([\s\S]*?)<\/style>/g)].map((m) => m[1]), [STYLE]);
  assert.doesNotMatch(html, /<script|\sstyle="|\son\w+="|\ssrc=|@import|url\((?!#)/i);
  assert.deepEqual([...html.matchAll(/<link [^>]*href="(?!data:)/g)], []);
});
