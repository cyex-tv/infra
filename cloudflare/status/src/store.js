// The D1 side (schema.sql): daily totals, each service's latest minute, the incidents, and one
// snapshot row of all three. The cron writes it; a visit reads only it, so visits cost one row.
//
// readStatus(db, now) answers
//   {
//     updatedAt: '2027-01-02T12:34:00.000Z' | null,   // the newest checked minute
//     stale: boolean,                                 // nothing checked for over 5 minutes
//     services: [{                                    // in the order of SERVICES
//       id, name,
//       state: 'up' | 'slow' | 'down' | 'unknown',    // unknown when its last check is stale
//       days: [{ day: 'YYYY-MM-DD', ok, slow, down,   // always 90, oldest first, today last;
//                partial?: true }],                   // minutes counted, all 0 without data.
//                                                     // partial: under 90 % of the day's minutes
//                                                     // were checked (never on the first day)
//       uptime: number | null,                        // percent 0..100 of checked minutes that
//     }],                                             // weren't down; null without data
//     incidents: [{ service: id, from: ISO, to: ISO | null, kind: 'down' }],
//   }                                                 // open ones first, then newest first

import { SERVICES } from './checks.js';

export const DAYS = 90;
export const STALE_MS = 5 * 60_000;
const MINUTE = 60_000;
const DAY_MINUTES = 1440;
/** Checks further apart than this don't make a streak together. */
const STREAK_GAP = STALE_MS / MINUTE;
const STREAK = 2;
const MAX_INCIDENTS = 100;
/** A day with less of its minutes checked than this is marked partial. */
const FULL_DAY = 0.9;

const iso = (minute) => new Date(minute * MINUTE).toISOString();
const dayOf = (minute) => iso(minute).slice(0, 10);

// A run is counted only while its minute is newer than the one stored, so a repeated or late cron
// run adds nothing. Runs before COUNT_STATE in the batch, which moves the stored minute.
const COUNT_DAY = `
INSERT INTO days (service, day, ok, slow, down)
SELECT ?1, ?2, ?3, ?4, ?5 WHERE NOT EXISTS (SELECT 1 FROM state WHERE service = ?1 AND minute >= ?6)
ON CONFLICT (service, day) DO UPDATE SET
  ok = ok + excluded.ok, slow = slow + excluded.slow, down = down + excluded.down`;

// bad and good are the lengths of the current streak; since is its first minute.
const COUNT_STATE = `
INSERT INTO state (service, minute, state, bad, good, since, first)
VALUES (?1, ?2, ?3, ?4, 1 - ?4, ?2, ?2)
ON CONFLICT (service) DO UPDATE SET
  bad = CASE WHEN excluded.bad = 0 THEN 0 WHEN excluded.minute - state.minute > ${STREAK_GAP} THEN 1 ELSE state.bad + 1 END,
  good = CASE WHEN excluded.good = 0 THEN 0 WHEN excluded.minute - state.minute > ${STREAK_GAP} THEN 1 ELSE state.good + 1 END,
  since = CASE WHEN (state.bad > 0) <> (excluded.bad > 0) OR excluded.minute - state.minute > ${STREAK_GAP}
    THEN excluded.minute ELSE state.since END,
  state = excluded.state,
  minute = excluded.minute
WHERE excluded.minute > state.minute`;

// Both act only for the run that owns the stored minute, and both are safe to repeat.
const OPEN_INCIDENT = `
INSERT OR IGNORE INTO incidents (service, started, ended, kind)
SELECT service, since, NULL, 'down' FROM state
WHERE service = ?1 AND minute = ?2 AND bad >= ${STREAK}
  AND NOT EXISTS (SELECT 1 FROM incidents WHERE service = ?1 AND ended IS NULL)`;

const CLOSE_INCIDENT = `
UPDATE incidents SET ended = (SELECT since FROM state WHERE service = ?1)
WHERE service = ?1 AND ended IS NULL
  AND EXISTS (SELECT 1 FROM state WHERE service = ?1 AND minute = ?2 AND good >= ${STREAK})`;

// Everything a visit shows, as one row. Last in the batch, so it holds what the run has just
// counted. json() keeps the inner lists from being stored as strings.
const WRITE_SNAPSHOT = `
INSERT OR REPLACE INTO snapshot (id, data) VALUES (1, json_object(
  'states', json((SELECT json_group_array(json_object('service', service, 'minute', minute, 'state', state, 'first', first))
    FROM state)),
  'days', json((SELECT json_group_array(json_object('service', service, 'day', day, 'ok', ok, 'slow', slow, 'down', down))
    FROM days WHERE day >= ?1)),
  'incidents', json((SELECT json_group_array(json_object('service', service, 'started', started, 'ended', ended, 'kind', kind))
    FROM (SELECT * FROM incidents WHERE ended IS NULL OR ended >= ?2
      ORDER BY ended IS NULL DESC, started DESC LIMIT ?3)))
))`;

const firstDay = (minute) => dayOf(minute - (DAYS - 1) * DAY_MINUTES);

/** Records one run's results (`[{ id, state }]`) in one batch, which D1 runs as one transaction. */
export async function recordChecks(db, at, results) {
  const minute = Math.floor(at / MINUTE);
  const day = dayOf(minute);
  const statements = [];
  for (const { id, state } of results) {
    statements.push(
      db.prepare(COUNT_DAY).bind(id, day, Number(state === 'up'), Number(state === 'slow'), Number(state === 'down'), minute),
      db.prepare(COUNT_STATE).bind(id, minute, state, Number(state === 'down')),
      db.prepare(OPEN_INCIDENT).bind(id, minute),
      db.prepare(CLOSE_INCIDENT).bind(id, minute),
    );
  }
  if (minute % 60 === 0) {
    const oldest = minute - DAYS * DAY_MINUTES;
    statements.push(
      db.prepare('DELETE FROM days WHERE day < ?1').bind(dayOf(oldest + DAY_MINUTES)),
      db.prepare('DELETE FROM incidents WHERE ended < ?1').bind(oldest),
    );
  }
  statements.push(db.prepare(WRITE_SNAPSHOT).bind(firstDay(minute), minute - DAYS * DAY_MINUTES, MAX_INCIDENTS));
  await db.batch(statements);
}

export async function readStatus(db, now) {
  const [{ results }] = await db.batch([db.prepare('SELECT data FROM snapshot WHERE id = 1')]);
  const { states = [], days = [], incidents = [] } = results.length ? JSON.parse(results[0].data) : {};
  return statusOf(Number(now), states, days, incidents);
}

/** What is said when the database can't be read: no data, never "all good". */
export const emptyStatus = (now) => statusOf(Number(now), [], [], []);

function statusOf(at, states, days, incidents) {
  const today = Math.floor(at / MINUTE);
  const dates = Array.from({ length: DAYS }, (_, i) => dayOf(today - (DAYS - 1 - i) * DAY_MINUTES));
  // Minutes of today that a run should have counted by now; the one just over may still be running.
  const soFar = Math.max(0, (today % DAY_MINUTES) - 1);
  const fresh = (minute) => at - minute * MINUTE <= STALE_MS;
  const newest = states.reduce((max, row) => Math.max(max, row.minute), -1);
  const latest = new Map(states.map((row) => [row.service, row]));
  const totals = new Map(days.map((row) => [`${row.service} ${row.day}`, row]));

  const services = SERVICES.map(({ id, name }) => {
    const row = latest.get(id);
    let counted = 0;
    let downs = 0;
    const started = row ? dayOf(row.first) : null;
    const cells = dates.map((day, i) => {
      const { ok = 0, slow = 0, down = 0 } = totals.get(`${id} ${day}`) ?? {};
      counted += ok + slow + down;
      downs += down;
      const expected = i === DAYS - 1 ? soFar : DAY_MINUTES;
      const partial = started !== null && day > started && ok + slow + down < FULL_DAY * expected;
      return partial ? { day, ok, slow, down, partial } : { day, ok, slow, down };
    });
    return {
      id,
      name,
      state: row && fresh(row.minute) ? row.state : 'unknown',
      days: cells,
      uptime: counted ? (100 * (counted - downs)) / counted : null,
    };
  });

  return {
    updatedAt: newest < 0 ? null : iso(newest),
    stale: newest < 0 || !fresh(newest),
    services,
    // The snapshot is older than this request, so the 90 days are cut again.
    incidents: incidents
      .filter((row) => row.ended === null || row.ended >= today - DAYS * DAY_MINUTES)
      .sort((a, b) => (b.ended === null) - (a.ended === null) || b.started - a.started)
      .map((row) => ({
        service: row.service,
        from: iso(row.started),
        to: row.ended === null ? null : iso(row.ended),
        kind: row.kind,
      })),
  };
}
