# status.cyex.tv Worker

The public status page of cyex.tv. It runs on Cloudflare, not on the server, so it stays up when the
server is down.

## What it does

Every minute it checks four services:

| Name (id) | Address | Up when |
|---|---|---|
| Website (`website`) | `https://cyex.tv/` | 2xx |
| API (`api`) | `https://api.cyex.tv/health/ready`, which asks the database | 2xx |
| Event API (`events`) | `https://api.cyex.tv/v1/events` | the socket opens, or the service answers 429 |
| CDN (`cdn`) | `CDN_CHECK_URL` in `wrangler.toml` | 200, or a 404 with the headers our Caddy sets |

- A check has 10 s, is tried once more before it counts as down, and counts as slow above 3 s.
  Redirects to another host are not followed and count as down. No body is read or stored.
- Two failed minutes open an incident, two good ones close it.
- `/` is the page (no script, nothing from elsewhere), `/api/status.json` the same as JSON, open to
  other sites. Both are kept at the edge for 30 s. A visit reads one database row, which the last
  run wrote.
- Daily totals are kept 90 days. A day with under 90 % of its minutes checked is marked partial.
  All times are UTC.
- When the last check is over 5 minutes old, the page says it has no fresh data.
- No secrets and no data about visitors.

Don't have cyex.tv pages poll the JSON: every request counts against the account's daily limit.

## What it cannot see

- The checks come from the same Cloudflare zone, so they skip our own WAF rules and Worker routes
  (the `cdn.cyex.tv` resize Worker too). Something that blocks visitors there doesn't show.
- The website check shows that the web server answers, not that every page works.
- The Event API check stops once the connection opens; it does not check that events arrive.
- A Cloudflare outage can take this page down together with the site.

Tests (Node 22.13 or later, for the built-in SQLite; no packages):
`cd cloudflare/status && npm test`.

## First deploy

You need the Cloudflare account that holds the `cyex.tv` zone, and Node on your computer. Commands
run in `cloudflare/status/`.

1. Look at what the account already uses. The free plan's 100.000 requests a day and 5 cron
   triggers are shared by every Worker on the account, `cdn-resize` included if it is deployed.
   **Workers & Pages** shows today's requests; each Worker's **Settings** → **Trigger Events** shows
   its cron triggers. This Worker needs one trigger.
2. Run the tests: `npm test`.
3. Log in: `npx wrangler@4 login` (opens the browser).
4. Create the database: `npx wrangler@4 d1 create cyex-tv-status`. It prints a `database_id`. If it
   offers to add the database to the config file, say no.
5. Put that id into `wrangler.toml`, in place of `00000000-0000-0000-0000-000000000000`. The id is
   not a secret; commit it, so the next deploy has it.
6. Create the tables: `npx wrangler@4 d1 execute cyex-tv-status --remote --file schema.sql`.
   `--remote` matters: without it only a copy on your computer is changed. Running it again is safe.
7. In the `cyex.tv` zone under **DNS**, make sure there is no record named `status`. A CNAME there
   makes the next step fail.
8. Deploy: `npx wrangler@4 deploy`. This also sets up the custom domain `status.cyex.tv` (with its
   DNS record and certificate) and the cron trigger, both from `wrangler.toml`.
9. Add the rules below.
10. Open `https://status.cyex.tv`. A new cron trigger can take up to 15 minutes to start; until
    then the page says "No data yet". The certificate can take a few minutes too.

To check afterwards: **Workers & Pages** → `cyex-tv-status` → **Settings** → **Trigger Events** lists
the latest runs, and `npx wrangler@4 tail cyex-tv-status` shows errors live. If a service shows as
down while it works in your browser, look in the zone's **Security** → **Events** for blocked
requests from the check (user agent `cyex.tv status check`).

### Rules in the zone

**Block what the page never needs**, so that it doesn't count as a Worker request. `cyex.tv` zone →
**Security** → **Security rules** → **Create rule** → **Custom rules**, name `status.cyex.tv: only
the page`, action **Block**:

```
(http.host eq "status.cyex.tv" and (not http.request.method in {"GET" "HEAD"} or not http.request.uri.path in {"/" "/api/status.json"} or http.request.uri.query ne ""))
```

The free plan has 5 custom rules per zone. If all are taken, join this expression to one that also
blocks, with `or`.

**Check the cache rules** (**Caching** → **Cache Rules**). No "cache everything" or "bypass cache"
rule may cover `status.cyex.tv`, `cyex.tv` or `api.cyex.tv` as a whole: a kept copy would hide an
outage from the checks. The `api.cyex.tv` rules for named read paths are fine; they include neither
address checked here.

## Post a note

Notes show above the services. Edit `notes.json`, newest first:

```json
[
  {
    "at": "2027-01-02T18:00:00Z",
    "title": "Maintenance",
    "text": "Uploads pause for about 10 minutes."
  }
]
```

`at` is UTC, `title` is optional, `text` is plain text (HTML shows as typed). Then `npm test`,
commit and `npx wrangler@4 deploy`. It shows within about 30 s. To take a note down, remove it and
deploy again; `[]` means no notes.

## Roll back

`npx wrangler@4 rollback` puts an earlier deployed version back (it lists them to pick from; notes go
back with it, since they are part of the code). The database is not changed by this. Afterwards
revert the commit too, or the next deploy brings the change back.

Wrong data in the database can be undone for the last 7 days:
`npx wrangler@4 d1 time-travel restore cyex-tv-status --timestamp <RFC 3339 time>`. The page follows
with the next run.

To take the page down: `npx wrangler@4 delete` (from this folder). The database stays until you
delete it.

## Cost

Nothing on the Workers Free plan. Limits as Cloudflare documents them (checked 2027/01/02); daily
ones reset at 00:00 UTC:

| Limit (free) | This Worker |
|---|---|
| 100.000 Worker requests a day, [for the whole account](https://developers.cloudflare.com/workers/platform/limits/) | 1.440 cron runs, plus every visit and JSON request, also those answered from the edge copy |
| 10 ms CPU a request or cron run | one page render or four checks |
| 5 cron triggers an account | 1 |
| [D1](https://developers.cloudflare.com/d1/platform/pricing/): 100.000 rows written a day | 9 a minute and a few for incidents, about 13.000 a day |
| D1: 5.000.000 rows read a day | 1 for each fresh page or JSON; each run reads the 90 days again, a few hundred rows, well under 1.000.000 a day |
| D1: [500 MB a database](https://developers.cloudflare.com/d1/platform/limits/) | 90 days of totals, far below |

The one that can run out is Worker requests, shared with every other Worker on the account. Past the
limit, visitors of this page get Cloudflare's error 1027 until 00:00 UTC. On the free plan nothing is
billed.
