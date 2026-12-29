# cyex.tv infra

Deployment, Cloudflare configuration, backups and runbooks for cyex.tv.

What lives here:
- the production compose for the api, events, worker, web, `tv-db`, `tv-s3` and `tv-cdn` containers;
- Cloudflare: the `cyex.tv` zone, DNS, tunnel hostnames (`cdn.cyex.tv` is one: the self-hosted CDN, `docs/self-hosted-cdn.md`);
- backups: the nightly `tv-db` dump, the pictures, restore steps;
- runbooks: incidents, takedowns, restores.

cyex.tv is separate from cyex.app. Nothing here changes cyex-api's containers, config or Cloudflare rules.

No secrets in this repo; it is public. Values go in `.env` files on the host or in a secrets manager, and examples live in `*.example` files.

Status: Phase 9 in progress. See the plan in [cyex-tv/platform](https://github.com/cyex-tv/platform).

| Where | What |
|---|---|
| `compose/docker-compose.yaml` | every container, on a network for visitors, one for the database and one for storage; ports on 127.0.0.1, resource limits |
| `env/` | the env files as examples; the real ones live in `/srv/cyex-tv/infra/env/` on the host (gitignored) |
| `scripts/` | `install.sh` (first install), `deploy.sh` (updates, and back), `compose.sh` (docker compose with this server's files), `preflight.sh` (env check), `smoke.sh`, `prelaunch.sh` (the launch checklist, on the server), `finish-setup.sh` (puts right what the checklist finds: storage settings, file rights, alerts, backups and their keys, cron) |
| `docs/deploy.md` | the host layout (`/srv/cyex-tv/infra`, `/srv/cyex-tv/platform`), first deploy, updates, rollback |
| `docs/offline-screens.md` | setting up offline screens: the R2 bucket, `media.cyex.tv` and the media worker |
| `docs/tunnel.md` | the new tunnel hostnames (`api.cyex.tv`, `cyex.tv`), cyex.app untouched |
| `backups/`, `docs/backups.md` | the nightly backup, off-host and encrypted, and the restore test |
| `docs/restore-production.md` | restoring the live database or the pictures, step by step |
| `db/`, `docs/database-role.md` | a database role for the services that isn't the superuser, and the steps to it |
| `docs/monitoring.md`, `docs/incidents.md` | health, logs, alerts to build, the incident process |
| `docs/launch.md` | the launch checklist |
| `cloudflare/cdn-resize/` | the `cdn.cyex.tv` Worker that resizes pictures on request (`?w=`, `?format=`; platform ADR 0037), deployed by the owner |

Licence: [AGPL-3.0](LICENSE).
