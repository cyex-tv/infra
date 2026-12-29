# Env files

On the server the infra repo is at `/srv/cyex-tv/infra` and the real env files sit next to the
committed `*.env.example` files, in `/srv/cyex-tv/infra/env/` (override with `CYEXTV_ENV_DIR`). The
compose file, `scripts/install.sh`, `scripts/preflight.sh`, `monitoring/check.sh` and the backup
scripts all read from there. The platform checkout is `/srv/cyex-tv/platform`.

Copy each `.example`, drop the `.example`, and fill in the values. Real values never go in this
repo or a chat.

- `.gitignore` has `env/*.env` (and keeps `!env/*.env.example`), so `git add` skips them.
- Directory `770`, files `640`, owner `root`, group `docker`. `scripts/install.sh` sets this and
  refuses to run if a file is readable by everyone.
- The group writes in the directory because `git pull` replaces the examples in it. That gives nobody more
  than they have: whoever may use Docker can start a container that writes to the whole disk, as root. So
  only people you would give root belong in the `docker` group.
- `scripts/install.sh` and `scripts/preflight.sh` fail if `git ls-files env/` lists anything other
  than the examples and this README.

| File | For | Needs |
|---|---|---|
| `db.env` | `tv-db` | a strong `POSTGRES_PASSWORD` |
| `api.env` | api | the database URL, OAuth clients, the owner, storage, the CDN URL, the Cloudflare purge token, Stripe and Polar |
| `events.env` | events | the database URL |
| `worker.env` | worker | the database URL, storage, the Cloudflare purge token, and the Stripe key and Polar access token from `api.env` |
| `media-worker.env` | `tv-media-worker` | optional, offline screens (`docs/offline-screens.md`): the database URL, the R2 bucket, the purge token. The service starts only when this file exists |
| `s3.env` | `tv-s3` and the bucket init | `ROOT_ACCESS_KEY` and `ROOT_SECRET_KEY`, the same pair as the S3 keys in `api.env` and `worker.env` |
| `cdn.env` | `tv-cdn` | optional: the CDN's rate limits, timeouts and host name (`cdn.env.example`) |
| `compose.env` | the compose file, the backup, the checks | optional: `CDN_DATA_DIR` when the pictures are in another folder, and the addresses the website is built with |
| `check.env` | `monitoring/check.sh` | the alert webhook |
| `backup.env` | `backups/backup.sh` | optional: the rclone remote, the age public key for the dumps and the `crypt` remote for the pictures (`docs/backups.md`). `finish-setup.sh` fills it in |

The database URL points at the compose service: `postgres://cyextv:<password>@tv-db:5432/cyextv`.
