# Monitoring

What PLAN.md Phase 9 asks for, and how far it is.

## Health
`GET /health` (the process is up) and `GET /health/ready` (the database answers) on the api;
`GET /health` on events. The compose health checks use them.

## Logs
Every service logs JSON to stdout (`CYEX_TV_LOG_FORMAT=json`); the compose keeps 5 × 20 MB per
container. Errors carry `level=ERROR`.

## Metrics
api, events and worker serve Prometheus metrics at `GET /metrics` on port 9100 inside their Docker
networks (`CYEX_TV_METRICS_BIND`). No port is published and no tunnel route points there.
Read one by hand:
```bash
docker exec cyex-tv-worker-1 curl -fs http://127.0.0.1:9100/metrics
```

| Metric | Where | What |
|---|---|---|
| `cyex_tv_http_requests_total` | api, events | requests by method, route pattern and status |
| `cyex_tv_http_request_duration_seconds` | api, events | histogram, same labels |
| `cyex_tv_hub_subscribers`, `cyex_tv_hub_topics` | api, events | live-update connections and topics |
| `cyex_tv_db_pool_connections`, `cyex_tv_db_pool_idle` | api, events | the database pool |
| `cyex_tv_jobs` | worker | jobs not done, by kind and state (`due`, `waiting`, `running`, `failed`) |
| `cyex_tv_jobs_finished_total`, `cyex_tv_job_duration_seconds` | worker | attempts by kind and outcome |
| `cyex_tv_metrics_db_up` | worker | whether the scrape reached `tv-db` |

A Prometheus and Grafana can scrape these later by joining `cyextv-database`, the one network all of
them are on; v1 doesn't need them.

## Alerts
`monitoring/check.sh`, from cron every 5 minutes, posts to a webhook (`env/check.env.example`).
A check alerts after failing twice in a row (about 10 minutes), and again when it clears. An alert the
webhook doesn't take is sent again by the next run:

| Check | Fails when |
|---|---|
| `api` | `/health/ready` doesn't answer (the api or `tv-db` is down) |
| `events` | `/health` on events doesn't answer |
| `web` | the website doesn't answer on `/developers` |
| `cdn` | `https://cdn.cyex.tv/emotes/health-probe` answers anything but 404 or 200 (Caddy or the host is down; a 429 from your own address counts as a fail, so the check runs from the host itself) |
| `cdn-files` | (hourly, needs `jq`) a published emote, badge or paint whose picture the CDN doesn't have: the API's emote search and `/v1/cosmetics` are listed and each first file is asked for on `https://cdn.cyex.tv`, as a visitor's browser does. Names the first five. Also when the API can't list them |
| `cdn-origin` | (hourly) one of these files isn't on this server any more, although Cloudflare may still have a copy; or a file nobody has isn't answered with 404, or takes more than 3 s to start (`CYEXTV_CDN_MISS_MAX`): the way through the tunnel to tv-cdn is down or slow, and every first view of a picture waits that long |
| `worker` | the worker isn't running, or its metrics don't answer |
| `worker-db` | the worker can't reach `tv-db` |
| `media-worker` | (only with `media-worker.env`) the media worker isn't running, or its metrics don't answer |
| `queue` | more than 100 jobs are due (the worker is stuck or too slow) |
| `removals` | deleting a taken-down picture, a removed profile picture or offline screen, or clearing it from Cloudflare's cache, was tried three times and isn't done, or was given up: it may still be public |
| `cancels` | the same for ending a subscription at Polar or Stripe: it would renew |
| `storage` | `tv-s3` doesn't answer, or the worker logged errors from tv-s3 or R2 in the last 10 minutes |
| `disk` | the Docker disk is 80 % full or more |
| `disk-pictures`, `disk-backups` | the same for the folder of the pictures (`CDN_DATA_DIR`) and that of the dumps (`/var/backups/cyextv`), each only where it is on another disk than the ones before it |
| `backup` | the last nightly backup in which every step worked is over 26 hours old (`docs/backups.md`; `/var/log/cyextv-backup.log` says why). Off with `CYEXTV_BACKUP_ELSEWHERE=yes` in `check.env`, for a backup of your own, while `backup.env` names no `CYEXTV_BACKUP_REMOTE` |
| `r2-usage` | (optional, hourly) this month's R2 storage, class A or class B operations pass 80 % of the free tier (10 GB, 1.000.000, 10.000.000), counted across the whole Cloudflare account. Alerts on the first run, since usage only grows within a month |

Install:
```bash
E=${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}
sudo cp env/check.env.example "$E/check.env" && sudo chown root:docker "$E/check.env" && sudo chmod 640 "$E/check.env"
sudo mkdir -p /var/lib/cyextv-check && sudo chown "$USER" /var/lib/cyextv-check
( crontab -l 2>/dev/null; echo '*/5 * * * * /srv/cyex-tv/infra/monitoring/check.sh >> /var/log/cyextv-check.log 2>&1' ) | crontab -
```
Test the webhook once by stopping the events service for 10 minutes, or by setting
`CYEXTV_DUE_MAX=-1` for two runs.

The R2 check needs `jq` on the host and, in `check.env`, the account ID and an Account API
token with only **Account Analytics: Read**. Storage is the month's current size, an
approximation of R2's GB-month average. Also set Cloudflare's own billing notification
(Notifications → Add → Usage Based Billing) as the backstop.

## When the server itself is gone
Nothing that runs on the server can say so. Cloudflare can: **Notifications**, **Add**, **Tunnel Health
Alert**, a name and your email address, **Save**. It is free and tells you when the tunnel, and with it
the server or its line, goes down and comes back.

## Status page
`https://status.cyex.tv` is what visitors see: a Cloudflare Worker (`cloudflare/status/`) that checks
the Website, API, Event API and CDN every minute, keeps 90 days and stays up when the server is down.
It sends no alerts; those stay with `check.sh` above and the tunnel alert. Deploying it, posting a
note, rolling back and what it can't see: [`cloudflare/status/README.md`](../cloudflare/status/README.md).

## Still open
- Error tracking (for example a self-hosted GlitchTip, so no data leaves for a third party). The
  JSON logs and the `api` and `storage` checks cover v1.
