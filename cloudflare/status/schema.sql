-- The status Worker's D1 tables. Safe to run again:
--   wrangler d1 execute cyex-tv-status --remote --file schema.sql
-- Times are whole minutes since 1970 (UTC).

CREATE TABLE IF NOT EXISTS days (
  service TEXT NOT NULL,
  day TEXT NOT NULL,
  ok INTEGER NOT NULL,
  slow INTEGER NOT NULL,
  down INTEGER NOT NULL,
  PRIMARY KEY (service, day)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS state (
  service TEXT PRIMARY KEY,
  minute INTEGER NOT NULL,
  state TEXT NOT NULL,
  bad INTEGER NOT NULL,
  good INTEGER NOT NULL,
  since INTEGER NOT NULL,
  first INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS incidents (
  service TEXT NOT NULL,
  started INTEGER NOT NULL,
  ended INTEGER,
  kind TEXT NOT NULL,
  PRIMARY KEY (service, started)
) WITHOUT ROWID;

-- One row (id 1): what visitors are shown, as JSON, rewritten by each run.
CREATE TABLE IF NOT EXISTS snapshot (
  id INTEGER PRIMARY KEY,
  data TEXT NOT NULL
);
