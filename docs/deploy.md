# Deploying cyex.tv

## Layout on the host

| Path | What |
|---|---|
| `/srv/cyex-tv/infra` | this repo, cloned |
| `/srv/cyex-tv/infra/env` | the real env files (`db.env`, `api.env`, `events.env`, `worker.env`, `check.env`, optionally `media-worker.env`, `backup.env` and `compose.env`). Gitignored (`env/*.env`), directory `770` and files `640`, `root:docker` (`env/README.md` says why). Never committed |
| `/srv/cyex-tv/platform` | the cyex-tv/platform checkout the images build from |

`CYEXTV_ENV_DIR` overrides the env location everywhere (compose, install, preflight, the cron
scripts); the default is `/srv/cyex-tv/infra/env`. Compose reads each file as
`${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}/<name>.env`.

## The short way

On the host, as a user in the `docker` group:
```bash
sudo mkdir -p /srv/cyex-tv && sudo chown "$USER" /srv/cyex-tv
git clone https://github.com/cyex-tv/infra /srv/cyex-tv/infra
# Put your filled env files in /srv/cyex-tv/infra/env/ (from env/*.env.example; see env/README.md)
sudo /srv/cyex-tv/infra/scripts/install.sh
```
Files made elsewhere can be copied in by passing their folder: `sudo scripts/install.sh <folder>`
copies them into the env dir. The script clones or updates the platform next to this repo
(`/srv/cyex-tv/platform`), sets the permissions, refuses to go on if an env file is tracked by git
or readable by everyone, runs `scripts/preflight.sh`, builds and starts everything, waits for it to
answer, and installs the backup and check cron jobs. If it stops half way, put right what it names and run
it again. Once there is an api container it changes nothing: updates go through `scripts/deploy.sh`
("Updating" below), which can go back. After the first install, add
the tunnel hostnames (`docs/tunnel.md`), run `scripts/smoke.sh` from anywhere, and do
`docs/first-sweep.md`.

The env files stay in `env/`; there is nothing to delete afterwards.

## By hand

First time, on the host (as a user in the `docker` group):

1. Check out both repos under `/srv/cyex-tv`:
   ```bash
   git clone https://github.com/cyex-tv/platform /srv/cyex-tv/platform
   git clone https://github.com/cyex-tv/infra /srv/cyex-tv/infra
   ```
2. Put the env files in `/srv/cyex-tv/infra/env/` (see `env/README.md`): directory `770`, files
   `640`, owned by root, group `docker`. `git -C /srv/cyex-tv/infra status` must not list them.
3. Start it:
   ```bash
   cd /srv/cyex-tv/infra
   scripts/compose.sh build --pull
   scripts/compose.sh up -d
   ```
   The api runs the database migrations on start. `scripts/compose.sh` is `docker compose` with this
   server's env files, `compose.env` and the parts that are set up here; use it for every compose
   command.
4. Add the tunnel hostnames (`docs/tunnel.md`).
5. Check:
   ```bash
   curl -fs http://127.0.0.1:8080/health/ready
   curl -fs https://api.cyex.tv/health
   ```
6. Install the nightly backup (`backups/backup.sh`) and run the restore test once
   (`backups/restore-test.sh`); write the result in `docs/restores.md`.
7. Install the alert check (`docs/monitoring.md`).

## Updating

```bash
/srv/cyex-tv/infra/scripts/deploy.sh
```
It pulls both repos and checks the env files (`scripts/preflight.sh`), builds the new images on the
newest base images while the old containers keep serving, then swaps only the containers that
changed. At the end it looks at every service: api, events, web, the worker, the media worker where
there is one, `tv-s3`, and `tv-cdn` with a picture of a listed emote. The Rust compiler gets 2 cores
(`CYEXTV_BUILD_JOBS=4 scripts/deploy.sh` for more) and keeps its compiled dependencies between
builds, so a normal deploy compiles only what changed: the site stays responsive during the build,
and the swap itself is a few seconds per service. A failed build changes nothing, and neither does an
env file that misses something: the script says which line to add.

When every service answers but compose couldn't start every container, the script ends with an error, not
with "deployed": some containers may be the ones from before. Put right what compose names, then run
`scripts/compose.sh up -d --no-build`.

With `media-worker.env` in place the media worker is built and swapped too
(`docs/offline-screens.md`). Its first build also compiles ffmpeg, which takes some minutes.

Avoid `up -d --build` for updates: it builds with every core while the site runs on the same
machine.

Migrations are forward-only and additive within v1, so the api can start on the new schema
while the old events and worker are still running for a moment.

## Rolling back

```bash
/srv/cyex-tv/infra/scripts/deploy.sh --back
```
swaps back to the images that ran before the last deploy, within seconds and without building: each
deploy names them `<image>:previous` first, if they worked. The same command once more returns to the
newer ones. The checkouts stay where they are, so the next deploy builds the newest commit again: fix
or revert it on `main` first.

It takes back images only (Caddy's rules are in one). When the compose file or a script is the
problem, check out this repo's commit before it, `git -C /srv/cyex-tv/infra checkout <commit>`, and run
`scripts/deploy.sh --no-pull`. The same works for a platform commit further back than the last deploy.
`git checkout main` in that repo ends it.

The database keeps its migrations: they only ever add, and one that is wrong is fixed by a new one. The
api starts on a database that a later build has migrated, and its image says so in a label. One without
the label, from before the platform commit "fix: start on a database that a later build has migrated",
stops with `VersionMissing`, so don't go back past that commit. In the deploy that first brings it there
is no way back: when something doesn't come up, `deploy.sh` says that, and `--back` changes nothing as long
as the new api works. Fix it forward.

The api changes the database first and answers only then. `deploy.sh` waits about two minutes for each
service, and changing a very large table can take longer: the api then doesn't answer, and its log has no
error. Leave it running, start nothing again, and look at what the database does:
```bash
docker exec -i cyextv-db psql -U cyextv -d cyextv -c "SELECT now() - query_start AS since, wait_event_type, left(query, 60) AS query FROM pg_stat_activity WHERE datname = 'cyextv' AND state <> 'idle' AND pid <> pg_backend_pid() ORDER BY 1 DESC;"
```
`Lock` in the second column means that it waits for something else, a dump for example, and goes on when that
is done. Don't deploy while a backup runs (the nightly one starts at 03:30).

Before such a deploy swaps anything, it dumps the database into the nightly backup's folder
(`/var/backups/cyextv`, or `CYEXTV_BACKUP_DIR` in `backup.env`) and says so. No `backup.env` is needed. Where
that folder is root's, it asks for your sudo password. Without a dump it stops, and the site runs on as
before. With a fresh backup of your own you can go on without one:
```bash
/srv/cyex-tv/infra/scripts/deploy.sh --no-dump
```
The dump is for the worst case only, because everything since then is lost with it: steps 1 to 5 of
`docs/restore-production.md`, then `scripts/deploy.sh --back` in place of step 7's `up -d`. That starts the
images from before on the database from before.

## When the database doesn't start

`deploy.sh` stops at once when `tv-db` isn't healthy, because nothing else starts without it. See why:
```bash
cd /srv/cyex-tv/infra
scripts/compose.sh logs --tail 50 tv-db
```
- `No space left on device`: make room (`docker builder prune` frees the most).
- `Permission denied`, `Operation not permitted` or `Read-only file system`: the compose file gives it fewer
  rights than it needs here. Check out the commit before it, as above.

Then start everything, without another deploy: `scripts/compose.sh up -d --no-build`.
