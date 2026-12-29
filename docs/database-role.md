# A database role of the services' own

`cyextv`, the user in `db.env`, is the Postgres superuser: the image makes it one, and Postgres never lets
its first user stop being one. A service that connects as it can do anything in the database and run
programs in the `tv-db` container. These steps give the services another role, `cyextv_app`, which owns the
tables and can't do more than that. `cyextv` stays for you, the backup and the restore, all of which
reach Postgres from inside its container.

All services share the one role. The narrower ones platform ADR 0002 describes, one per service, can
follow later the same way.

Nothing here stops the site, and until step 6 every step can be taken back by itself. Commands run on the
server in `/srv/cyex-tv/infra`, as a user in the docker group. Allow half an hour.

## Steps
1. A backup, and see that it says "every step worked" (as the user whose crontab has it):
   ```bash
   backups/backup.sh
   ```
2. One service first. Make a password with `openssl rand -hex 32` and write it into `env/events.env`, but
   don't restart anything yet:
   ```
   CYEX_TV_DATABASE_URL=postgres://cyextv_app:<the new password>@tv-db:5432/cyextv
   ```
3. Make the role with that password and hand it the tables. The running services don't notice:
   ```bash
   db/app-role.sh
   ```
   It ends with `cyextv_app has the tables, and signs in with the password in the env files`. `canceling
   statement due to lock timeout` means that a table was busy: nothing was changed, run it again.
4. Start that service with it:
   ```bash
   scripts/compose.sh up -d events
   curl -fs http://127.0.0.1:8081/health && scripts/compose.sh logs --since 2m events
   ```
5. Then the others: the same URL in `env/api.env`, `env/worker.env` and, where there is one,
   `env/media-worker.env`. The script runs once more, in case a deploy added tables since:
   ```bash
   db/app-role.sh && scripts/preflight.sh && scripts/compose.sh up -d
   curl -fs http://127.0.0.1:8080/health/ready
   docker exec cyextv-db psql -U cyextv -d cyextv -tAc "SELECT usename, count(*) FROM pg_stat_activity WHERE datname = 'cyextv' AND client_addr IS NOT NULL GROUP BY 1"
   ```
   The last one may only name `cyextv_app`. Upload an emote and watch it become ready: that takes the api
   and the worker through most of what they do.
6. After a day or two without trouble, give the superuser a new password: the old one was in every
   service's env file. `docs/incidents.md`, "Changing the database password", but in its step 3 only
   `db.env`.

## Back
Up to step 5, at any time: put the old URL (user and password from `db.env`) back into the env file and run
`scripts/compose.sh up -d`. A superuser may use every table whoever owns it, so nothing in the database has
to be undone. After step 6 the same works with the new password from `db.env`.

## From then on
- After a restore, everything belongs to `cyextv` again: run `db/app-role.sh` before the api starts
  (`docs/restore-production.md`, step 5). In a new, empty Postgres it also makes the role, with the password
  the env files have.
- On a new server `scripts/install.sh` runs it before the services start.
- An older deployment that is started with the old URL and adds tables does the same as a restore: run it
  again.
- To change the role's password, write the new one into every env file that has the role, then
  `db/app-role.sh && scripts/compose.sh up -d`.
