import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import { SERVICES } from '../src/checks.js';
import { DAYS, emptyStatus, readStatus, recordChecks, STALE_MS } from '../src/store.js';

const SCHEMA = readFileSync(new URL('../schema.sql', import.meta.url), 'utf8');
const MINUTE = 60_000;
const DAY = 86_400_000;
const T = Date.parse('2027-01-02T12:01:00.000Z');

/** D1 as the store uses it: a batch is one transaction. ?1 style numbers become names. */
function d1() {
  const sqlite = new DatabaseSync(':memory:');
  sqlite.exec(SCHEMA);
  const run = ({ sql, args }) => {
    const named = Object.fromEntries([...sql.matchAll(/\?(\d+)/g)].map(([, n]) => [`p${n}`, args[n - 1]]));
    const statement = sqlite.prepare(sql.replace(/\?(\d+)/g, ':p$1'));
    return { results: Object.keys(named).length ? statement.all(named) : statement.all() };
  };
  const db = {
    sqlite,
    batches: [],
    prepare: (sql) => ({ sql, args: [], bind: (...args) => ({ sql, args }) }),
    async batch(statements) {
      db.batches.push(statements.length);
      sqlite.exec('BEGIN');
      try {
        const results = statements.map(run);
        sqlite.exec('COMMIT');
        return results;
      } catch (error) {
        sqlite.exec('ROLLBACK');
        throw error;
      }
    },
  };
  return db;
}

const all = (db, sql) => db.sqlite.prepare(sql).all().map((row) => ({ ...row }));
const run = (db, at, state) => recordChecks(db, at, [{ id: 'api', state }]);

/** One run a minute from `from`; 'u', 's' or 'd' each. */
async function minutes(db, from, pattern) {
  const states = { u: 'up', s: 'slow', d: 'down' };
  for (const [i, c] of [...pattern].entries()) await run(db, from + i * MINUTE, states[c]);
}

const api = async (db, at) => (await readStatus(db, at)).services.find((s) => s.id === 'api');
const incidents = async (db, at) => (await readStatus(db, at)).incidents;
const iso = (at) => new Date(at).toISOString();

test('the schema can be applied again without losing data', async () => {
  const db = d1();
  await run(db, T, 'up');
  db.sqlite.exec(SCHEMA);
  assert.equal(all(db, 'SELECT * FROM days').length, 1);
});

test('counts the minutes of a day by state; only down ones cost uptime', async () => {
  const db = d1();
  await minutes(db, T, 'uusd');
  const service = await api(db, T + 3 * MINUTE);
  assert.deepEqual(service.days.at(-1), { day: '2027-01-02', ok: 2, slow: 1, down: 1 });
  assert.equal(service.uptime, 75);
  assert.equal(service.state, 'down');
});

test('one bad minute opens nothing; two open an incident from the first', async () => {
  const db = d1();
  await minutes(db, T, 'ud');
  assert.deepEqual(await incidents(db, T + MINUTE), []);
  await run(db, T + 2 * MINUTE, 'down');
  assert.deepEqual(await incidents(db, T + 2 * MINUTE), [
    { service: 'api', from: iso(T + MINUTE), to: null, kind: 'down' },
  ]);
});

test('one good minute does not close it; two close it at the first good one', async () => {
  const db = d1();
  await minutes(db, T, 'ddudu');
  assert.equal((await incidents(db, T + 4 * MINUTE))[0].to, null);
  await run(db, T + 5 * MINUTE, 'slow');
  assert.deepEqual(await incidents(db, T + 5 * MINUTE), [
    { service: 'api', from: iso(T), to: iso(T + 4 * MINUTE), kind: 'down' },
  ]);
});

test('flapping every minute never opens one, and an open one stays one', async () => {
  const db = d1();
  await minutes(db, T, 'dudududu');
  assert.deepEqual(await incidents(db, T + 7 * MINUTE), []);
  await minutes(db, T + 8 * MINUTE, 'ddududdud');
  assert.equal((await incidents(db, T + 16 * MINUTE)).length, 1);
});

test('a second run of the same minute, or a late older one, adds nothing', async () => {
  const db = d1();
  await run(db, T, 'down');
  await run(db, T + 30_000, 'down');
  await Promise.all([run(db, T + MINUTE, 'up'), run(db, T + MINUTE, 'down')]);
  await run(db, T, 'down');
  const service = await api(db, T + MINUTE);
  assert.deepEqual(service.days.at(-1), { day: '2027-01-02', ok: 1, slow: 0, down: 1 });
  assert.equal(service.state, 'up');
  assert.deepEqual(await incidents(db, T + MINUTE), []);
});

test('bad minutes hours apart do not add up to an incident', async () => {
  const db = d1();
  await run(db, T, 'down');
  await run(db, T + 180 * MINUTE, 'down');
  assert.deepEqual(await incidents(db, T + 180 * MINUTE), []);
  await run(db, T + 181 * MINUTE, 'down');
  assert.equal((await incidents(db, T + 181 * MINUTE))[0].from, iso(T + 180 * MINUTE));
});

test('a few missed runs keep the streak; missed hours keep an open incident open', async () => {
  const db = d1();
  await run(db, T, 'down');
  await run(db, T + 5 * MINUTE, 'down');
  assert.equal((await incidents(db, T + 5 * MINUTE)).length, 1);
  await run(db, T + 200 * MINUTE, 'up');
  assert.equal((await incidents(db, T + 200 * MINUTE))[0].to, null);
  await run(db, T + 201 * MINUTE, 'up');
  assert.equal((await incidents(db, T + 201 * MINUTE))[0].to, iso(T + 200 * MINUTE));
});

test('days turn over at midnight UTC', async () => {
  const db = d1();
  const midnight = Date.parse('2027-01-03T00:00:00.000Z');
  await run(db, midnight - MINUTE, 'down');
  await run(db, midnight, 'up');
  const service = await api(db, midnight);
  assert.equal(service.days.length, DAYS);
  assert.equal(service.days[0].day, '2026-10-06');
  assert.deepEqual(service.days.slice(-2), [
    { day: '2027-01-02', ok: 0, slow: 0, down: 1 },
    { day: '2027-01-03', ok: 1, slow: 0, down: 0 },
  ]);
});

test('older than 5 minutes is stale, and no service reads as up', async () => {
  const db = d1();
  await recordChecks(db, T, SERVICES.map(({ id }) => ({ id, state: 'up' })));
  const edge = await readStatus(db, T + STALE_MS);
  assert.equal(edge.stale, false);
  assert.deepEqual(edge.services.map((s) => s.state), ['up', 'up', 'up', 'up']);
  const late = await readStatus(db, T + STALE_MS + 1);
  assert.equal(late.stale, true);
  assert.equal(late.updatedAt, iso(T));
  assert.deepEqual(late.services.map((s) => s.state), ['unknown', 'unknown', 'unknown', 'unknown']);
});

test('an old snapshot is stale and the 90 days still end today', async () => {
  const db = d1();
  await run(db, T, 'up');
  const later = await readStatus(db, T + 3 * DAY);
  assert.equal(later.stale, true);
  const { state, days } = later.services.find((s) => s.id === 'api');
  assert.equal(state, 'unknown');
  assert.equal(days.length, DAYS);
  assert.equal(days.at(-1).day, '2027-01-05');
  assert.deepEqual(days.at(-4), { day: '2027-01-02', ok: 1, slow: 0, down: 0 });
});

const marked = (service, day) => service.days.find((d) => d.day === day);
const setDay = (db, day, ok) => db.sqlite.prepare("INSERT OR REPLACE INTO days VALUES ('api', ?, ?, 0, 0)").run(day, ok);

test('a day with under 90 % of its minutes checked is partial, never the first one', async () => {
  const db = d1();
  await run(db, T, 'up');
  for (const [ok, partial] of [[1295, true], [1296, undefined], [1440, undefined], [0, true]]) {
    setDay(db, '2027-01-03', ok);
    await run(db, T + 2 * DAY + ok * MINUTE, 'up');
    const service = await api(db, T + 2 * DAY + ok * MINUTE);
    assert.equal(marked(service, '2027-01-03').partial, partial, `${ok} minutes`);
    assert.ok(!('partial' in marked(service, '2027-01-02')));
    assert.ok(!('partial' in marked(service, '2027-01-01')));
  }
});

test('a later day without any check is partial', async () => {
  const db = d1();
  await run(db, T, 'up');
  await run(db, T + 2 * DAY, 'up');
  assert.deepEqual(marked(await api(db, T + 2 * DAY), '2027-01-03'), {
    day: '2027-01-03', ok: 0, slow: 0, down: 0, partial: true,
  });
});

test('today is measured against the minutes so far', async () => {
  const at = Date.parse('2027-01-03T00:11:00.000Z');
  for (const [before, partial] of [[7, true], [8, undefined]]) {
    const db = d1();
    await run(db, T, 'up');
    setDay(db, '2027-01-03', before);
    await run(db, at, 'up');
    assert.equal((await api(db, at)).days.at(-1).partial, partial, `${before + 1} of 10`);
  }
});

test('without any data nothing is claimed', async () => {
  for (const status of [await readStatus(d1(), T), emptyStatus(T)]) {
    assert.equal(status.stale, true);
    assert.equal(status.updatedAt, null);
    assert.deepEqual(status.services.map((s) => [s.state, s.uptime]), SERVICES.map(() => ['unknown', null]));
    assert.deepEqual(status.incidents, []);
  }
});

test('on the hour, what is older than 90 days goes; open incidents stay', async () => {
  const db = d1();
  const hour = Date.parse('2027-01-02T12:00:00.000Z');
  const minute = hour / MINUTE;
  const day = (back) => iso(hour - back * DAY).slice(0, 10);
  const addDay = db.sqlite.prepare("INSERT INTO days VALUES ('api', ?, 1, 0, 0)");
  for (const back of [89, 90, 400]) addDay.run(day(back));
  const add = db.sqlite.prepare("INSERT INTO incidents VALUES (?, ?, ?, 'down')");
  add.run('website', minute - 100 * 1440, minute - 91 * 1440);
  add.run('events', minute - 100 * 1440, minute - 89 * 1440);
  add.run('cdn', minute - 200 * 1440, null);

  await run(db, hour - MINUTE, 'up');
  assert.ok(!(await api(db, hour)).days.some((d) => d.day === day(90)));
  assert.equal(all(db, 'SELECT * FROM days').length, 4);
  assert.equal(all(db, 'SELECT * FROM incidents').length, 3);

  await run(db, hour, 'up');
  assert.deepEqual(all(db, 'SELECT day FROM days ORDER BY day').map((r) => r.day), [day(89), day(0)]);
  assert.deepEqual((await incidents(db, hour)).map((i) => i.service), ['cdn', 'events']);
});

test('one batch a minute, and a day of writes is well in the free plan', async () => {
  const db = d1();
  const changes = () => db.sqlite.prepare('SELECT total_changes() AS n').get().n;
  const results = SERVICES.map(({ id }) => ({ id, state: 'down' }));
  await recordChecks(db, T, results);
  await recordChecks(db, T + MINUTE, results);
  const before = changes();
  await recordChecks(db, T + 2 * MINUTE, results);
  assert.equal(db.batches.length, 3);
  assert.equal(changes() - before, 9);
});

test('a run that fails part way records nothing', async () => {
  const db = d1();
  await assert.rejects(recordChecks(db, T, [{ id: 'api', state: 'up' }, { id: null, state: 'up' }]));
  assert.deepEqual(all(db, 'SELECT * FROM days'), []);
  assert.deepEqual(all(db, 'SELECT * FROM state'), []);
});
