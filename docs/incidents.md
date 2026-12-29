# Incidents

The documented process PLAN.md Phase 9 asks for, until there is a status page.

## When something is wrong

1. **Look** (from `/srv/cyex-tv/infra`): `scripts/compose.sh ps` and
   `scripts/compose.sh logs --since 30m <service>`.
   `curl -fs http://127.0.0.1:8080/health/ready` says whether the api reaches its database.
2. **Say so:** post in the cyex.tv announcements channel what's broken and that it's being
   looked at. Short, no blame, no guesses about the cause.
3. **Stop the harm first:** restart the one service (`scripts/compose.sh restart <service>`),
   or roll back (`docs/deploy.md`). A lost or damaged database: `docs/restore-production.md`. Never
   touch cyex-api's containers for a cyex.tv problem.
4. **Fix, then tell:** post when it's fixed and what users may notice (for example, emotes
   showing again after a refresh).
5. **Write it down:** a few lines in `docs/incidents/<yyyy-mm-dd>.md`: what happened, when, why,
   what changes so it doesn't again.

## What clients do on their own

- Chat clients keep the emotes they have and retry; nothing they show disappears because the
  api is down.
- The event socket sends `reconnect` on a planned restart; clients resume and replay what they
  missed (ADR 0005), within 24 h.

## Security incidents

A leaked secret: replace it first (Twitch, Kick, Stripe, Polar, Discord, R2, Cloudflare, the storage keys, the
database password below), then look for misuse. Personal data exposed: the owner decides on notifying
users and the Swiss FDPIC (revFADP), within the legal deadlines.

Where to look:
- the audit log (`/admin/audit`): what staff and accounts changed, and who did it;
- Cloudflare, the `cyex.tv` zone, Security, Events: what its rules stopped, with addresses;
- `scripts/compose.sh logs tv-cdn`: every request for a picture that reached the server.

The api keeps no line per request at `CYEX_TV_LOG=info`. `CYEX_TV_LOG=info,tower_http=debug` in `api.env`
writes one from the next start on, with method, path and status but no address.

### Changing the database password

Postgres reads `POSTGRES_PASSWORD` only when it makes a new database. Changing the env files alone
passes the preflight and locks every service out, so the role comes first:

1. Make the new one: `openssl rand -hex 32`. Letters and digits only, as it goes into the URLs as it is.
2. Give it to Postgres (asked twice, not shown):
   ```bash
   docker exec -it cyextv-db psql -U cyextv -d cyextv -c '\password cyextv'
   ```
   Open connections stay open, but new ones fail from now on. Go straight on.
3. Put it into `db.env` (`POSTGRES_PASSWORD`) and into the URL in `api.env`, `events.env`, `worker.env`
   and, where there is one, `media-worker.env`.
4. ```bash
   scripts/preflight.sh && scripts/compose.sh up -d
   curl -fs http://127.0.0.1:8080/health/ready
   ```
   The database restarts as well, so expect half a minute of errors.

If a service logs `password authentication failed`, its env file has another value than step 2 set. Repeat
step 2 with the value from `db.env`.
