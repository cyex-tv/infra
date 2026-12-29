# Restore tests

Every run of `backups/restore-test.sh`: when, which dump, the counts it printed, pass or fail. It fails
when the dump holds no accounts or is behind the migrations its database had when it was made, and it
removes its container with the data in it.

Runs made before it did that each left a full copy of the database in an unnamed Docker volume. This looks into every unnamed volume nothing uses and prints those with a database called `cyextv` in them:
```bash
for v in $(docker volume ls -qf dangling=true | grep -E '^[0-9a-f]{64}$'); do
    docker run --rm --network none -v "$v:/v:ro" postgres:17-alpine grep -qs cyextv /v/global/1262 && echo "$v"
done
```
(`global/1262` is where Postgres keeps the names of its databases.) Remove each one it prints with `docker volume rm <name>`; not with `docker volume prune`, as other projects on the host have volumes too.

What is backed up and how: `docs/backups.md`. Restoring for real: `docs/restore-production.md`. Restore tests of the pictures (the CDN data folder) go into the table below too.

The scripts run from `/srv/cyex-tv/infra` (backup cron, restore test); the env files they and the
stack read are in `/srv/cyex-tv/infra/env` (`CYEXTV_ENV_DIR`), see `env/README.md`.

| Date | Dump | Accounts | Emotes | Sets | Migration | Result |
|---|---|---|---|---|---|---|
| 2026/12/25 | cyextv-2026-12-25T105956Z.dump | 35 | 1220 | 75 | 20270306000101 | pass |
