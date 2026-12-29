#!/usr/bin/env bash
# The v1 alerts (PLAN.md Phase 9, docs/monitoring.md). Run every 5 minutes from cron, as a user
# in the docker group:
#   */5 * * * * /srv/cyex-tv/infra/monitoring/check.sh >> /var/log/cyextv-check.log 2>&1
#
# Each check is either ok or failing. A failing check alerts once when it starts and once when it
# clears, not every run; an alert the webhook refuses is sent again by the next run. Alerts go to
# CYEXTV_ALERT_WEBHOOK (a Discord or Slack-compatible incoming webhook taking {"content": "..."}),
# read from ${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}/check.env if present.
# Without a webhook the alerts are only logged.
set -uo pipefail

ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
[ -r "$ENV_DIR/check.env" ] && . "$ENV_DIR/check.env"
WEBHOOK="${CYEXTV_ALERT_WEBHOOK:-}"
STATE="${CYEXTV_CHECK_STATE:-/var/lib/cyextv-check}"
DUE_MAX="${CYEXTV_DUE_MAX:-100}"
DISK_MAX="${CYEXTV_DISK_MAX:-80}"
DISK_PATH="${CYEXTV_DISK_PATH:-/var/lib/docker}"
# R2 usage against the free tier (optional): an account API token with Account Analytics: Read.
CF_ACCOUNT="${CYEXTV_CF_ACCOUNT_ID:-}"
CF_TOKEN="${CYEXTV_CF_ANALYTICS_TOKEN:-}"
R2_WARN_PCT="${CYEXTV_R2_WARN_PCT:-80}"
mkdir -p "$STATE"

# value FILE NAME: the last assignment of NAME in an env file, quotes stripped.
value() { sed -n "s/^[[:space:]]*$2=//p" "$ENV_DIR/$1" 2> /dev/null | tail -n 1 | tr -d "\"'"; }

# The folder of the pictures (CYEXTV_CDN_DATA is its older name), and that of the dumps.
CDN_DATA="${CDN_DATA_DIR:-$(value compose.env CDN_DATA_DIR)}"
CDN_DATA="${CDN_DATA:-${CYEXTV_CDN_DATA:-$(value backup.env CYEXTV_CDN_DATA)}}"
CDN_DATA="${CDN_DATA:-/srv/cyex-tv/cdn/data}"
BACKUP_DIR="$(value backup.env CYEXTV_BACKUP_DIR)"
BACKUP_DIR="${BACKUP_DIR:-${CYEXTV_BACKUP_DIR:-/var/backups/cyextv}}"

now() { date -u +%FT%TZ; }

# notify MESSAGE: false when the webhook didn't take it.
notify() {
    echo "$(now) $1"
    [ -z "$WEBHOOK" ] && return 0
    local body
    body=$(printf '%s' "cyex.tv: $1" | sed 's/\\/\\\\/g; s/"/\\"/g')
    curl -fsS -m 10 -H 'Content-Type: application/json' -d "{\"content\":\"$body\"}" "$WEBHOOK" > /dev/null && return 0
    echo "$(now) the webhook refused the alert; the next run sends it again" >&2
    return 1
}

# save NAME STATE: in one move, so a full disk leaves the old state and not an empty file.
save() { { echo "$2" > "$STATE/.$1" && mv -f "$STATE/.$1" "$STATE/$1"; } 2> /dev/null; }

# report NAME ok|fail MESSAGE: alerts on a change only. A check must fail twice in a row (two
# runs, about 10 minutes) before it alerts, so one slow scrape doesn't page anyone.
report() {
    local name=$1 result=$2 message=$3 before
    before=$(cat "$STATE/$name" 2> /dev/null || echo ok)
    case "$result:$before" in
        ok:ok) ;;
        ok:alerted) notify "resolved: $name" && save "$name" ok ;;
        ok:*) save "$name" ok ;;
        fail:alerted) ;;
        # With nothing to remember the first time by, there is no second one: say it now.
        fail:ok) save "$name" pending || notify "FAILING: $name: $message (and $STATE can't be written)" ;;
        # The second time. An empty or broken state file says nothing, so it counts as one.
        fail:*) notify "FAILING: $name: $message" && save "$name" alerted ;;
    esac
}

# hourly NAME: whether NAME ran over an hour ago, and notes that it runs now. A note that can't be
# read counts as long ago.
hourly() {
    local last
    last=$(cat "$STATE/$1" 2> /dev/null)
    [[ "$last" =~ ^[0-9]+$ ]] && [ "$(( $(date +%s) - last ))" -lt 3600 ] && return 1
    date +%s > "$STATE/$1"
    return 0
}

container() {
    docker ps -q --filter label=com.docker.compose.project=cyex-tv \
        --filter "label=com.docker.compose.service=$1" | head -n 1
}

# 1. The api, the events service and the website answer.
if curl -fs -m 5 http://127.0.0.1:8080/health/ready > /dev/null; then
    report api ok ""
else
    report api fail "http://127.0.0.1:8080/health/ready does not answer"
fi
if curl -fs -m 5 http://127.0.0.1:8081/health > /dev/null; then
    report events ok ""
else
    report events fail "http://127.0.0.1:8081/health does not answer"
fi

if curl -fs -m 5 http://127.0.0.1:8082/developers > /dev/null; then
    report web ok ""
else
    report web fail "the website (http://127.0.0.1:8082) does not answer"
fi

# The CDN answers (a missing file is a 404, which is fine; a dead or erroring host is not).
cdn_url="${CYEXTV_CDN_URL:-https://cdn.cyex.tv}"
cdn_code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$cdn_url/emotes/health-probe")
if [ "$cdn_code" = 404 ] || [ "$cdn_code" = 200 ]; then
    report cdn ok ""
else
    report cdn fail "$cdn_url/emotes/health-probe answered ${cdn_code:-nothing} (want 404 or 200)"
fi

# 2. The worker keeps up: due jobs from its metrics (CYEX_TV_METRICS_BIND=0.0.0.0:9100).
worker=$(container worker)
if [ -z "$worker" ]; then
    report worker fail "the worker container is not running"
elif ! metrics=$(docker exec "$worker" curl -fs -m 5 http://127.0.0.1:9100/metrics); then
    report worker fail "the worker's metrics do not answer"
else
    report worker ok ""
    due=$(printf '%s\n' "$metrics" | awk '/^cyex_tv_jobs\{.*state="due"/ { n += $2 } END { print n + 0 }')
    if [ "$due" -gt "$DUE_MAX" ]; then
        report queue fail "$due jobs are due (more than $DUE_MAX)"
    else
        report queue ok ""
    fi
    if grep -q '^cyex_tv_metrics_db_up 0' <<< "$metrics"; then
        report worker-db fail "the worker can't reach tv-db"
    else
        report worker-db ok ""
    fi
fi

# Jobs that have to get through in the end: removals and the ends of subscriptions that gave up, or
# started three times and aren't done. The ends at Stripe have the same kind as those at Polar. The metrics don't tell these from jobs still waiting their turn.
stuck=$(docker exec cyextv-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tA -F " " -c "$1"' _ \
    "SELECT count(*) FILTER (WHERE kind <> 'polar.subscription_revoke'),
            count(*) FILTER (WHERE kind = 'polar.subscription_revoke')
       FROM jobs
      WHERE kind IN ('files.delete', 'avatar.delete', 'offline_screen.delete',
                     'offline_screen.forget_upload', 'polar.subscription_revoke')
        AND (state = 'failed' OR (state <> 'done' AND attempts >= 3))")
read -r removals cancels <<< "$stuck"
if ! [[ "$removals" =~ ^[0-9]+$ && "$cancels" =~ ^[0-9]+$ ]]; then
    report removals fail "tv-db doesn't say which removals failed"
else
    if [ "$removals" -gt 0 ]; then
        report removals fail "$removals removed pictures or screens may still be public: deleting them or clearing them from Cloudflare keeps failing (the logs of worker, or of tv-media-worker for screens, say why)"
    else
        report removals ok ""
    fi
    if [ "$cancels" -gt 0 ]; then
        report cancels fail "$cancels subscriptions that should end are still running at Polar or Stripe, and renew if nothing is done (the worker's log says why)"
    else
        report cancels ok ""
    fi
fi

# 3. Storage: tv-s3 answers (it refuses whoever doesn't sign, so any answer will do), and the worker
# logged no storage errors in the last 10 minutes.
storage=""
if [ -e "$ENV_DIR/s3.env" ]; then
    s3_code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:7070/)
    case "$s3_code" in
        '' | 000 | 5??) storage="tv-s3 doesn't answer on 127.0.0.1:7070 (${s3_code:-nothing}); " ;;
    esac
fi
if [ -n "$worker" ]; then
    errors=$(docker logs --since 10m "$worker" 2>&1 | grep -cE 'storage (answered|request failed)' || true)
    [ "$errors" -gt 0 ] && storage="$storage$errors storage errors in the worker's log in 10 minutes"
fi
if [ -n "$storage" ]; then report storage fail "$storage"; else report storage ok ""; fi

# The media worker, where offline screens are set up (docs/offline-screens.md).
if [ -e "$ENV_DIR/media-worker.env" ]; then
    media=$(container tv-media-worker)
    if [ -z "$media" ]; then
        report media-worker fail "the media worker container is not running"
    elif ! docker exec "$media" curl -fs -m 5 http://127.0.0.1:9100/metrics > /dev/null; then
        report media-worker fail "the media worker's metrics do not answer"
    else
        report media-worker ok ""
    fi
fi

# 4. Disks: Docker's, and those of the pictures and the dumps where these are on others.
# disk NAME PATH [HINT]
disk() {
    local used
    used=$(df --output=pcent "$2" | tail -n 1 | tr -dc '0-9')
    if [ -z "$used" ]; then
        report "$1" fail "can't tell how full $2 is${3:-}"
    elif [ "$used" -ge "$DISK_MAX" ]; then
        report "$1" fail "$2 is ${used} % full"
    else
        report "$1" ok ""
    fi
}
disk disk "$DISK_PATH" " (CYEXTV_DISK_PATH in check.env)"
seen=" $(stat -c %d "$DISK_PATH" 2> /dev/null) "
for folder in "disk-pictures $CDN_DATA" "disk-backups $BACKUP_DIR"; do
    name="${folder%% *}"
    folder="${folder#* }"
    [ -d "$folder" ] || continue
    device=$(stat -c %d "$folder" 2> /dev/null) || device="$folder"
    case "$seen" in
        # One alert per disk; an older one of this name is over.
        *" $device "*) report "$name" ok "" ;;
        *)
            disk "$name" "$folder"
            seen="$seen$device "
            ;;
    esac
done

# 5. The nightly backup: backups/backup.sh writes down when a run last had every step work. Until there
# is such a run, the time this check first looked counts. Nothing to look at where the owner's own backup
# runs elsewhere and this repo's has no remote (own_backup in scripts/finish-setup.sh): what was
# noted goes too, so that the check starts afresh without that line.
case "${CYEXTV_BACKUP_ELSEWHERE:-}" in yes | true | 1) elsewhere=1 ;; *) elsewhere=0 ;; esac
[ -z "$(value backup.env CYEXTV_BACKUP_REMOTE)" ] || elsewhere=0
[ "$elsewhere" = 1 ] || [ -s "$STATE/backup-watched" ] || date +%s > "$STATE/backup-watched"
last=$(cat "$STATE/backup-ok" 2> /dev/null || cat "$STATE/backup-watched" 2> /dev/null)
if [ "$elsewhere" = 1 ]; then
    rm -f "$STATE/backup" "$STATE/backup-watched"
elif ! [[ "$last" =~ ^[0-9]+$ ]]; then
    report backup fail "$STATE/backup-ok doesn't say when the last complete backup was"
elif [ "$(( $(date +%s) - last ))" -gt $(( 26 * 3600 )) ]; then
    report backup fail "the last complete backup is $(( ($(date +%s) - last) / 3600 )) hours old: /var/log/cyextv-backup.log says why"
else
    report backup ok ""
fi

# 6. R2 usage this month against the free tier, at most once an hour. The free tier is per
# Cloudflare account, so every bucket on the account counts. Needs jq.
if [ -n "$CF_ACCOUNT" ] && [ -n "$CF_TOKEN" ] && ! command -v jq > /dev/null; then
    echo "$(now) R2 usage: install jq (apt install jq) for this check" >&2
elif [ -n "$CF_ACCOUNT" ] && [ -n "$CF_TOKEN" ] && hourly r2-last; then
    start="$(date -u +%Y-%m-01T00:00:00Z)"
    end="$(date -u +%FT%TZ)"
    query='query($a: String!, $s: Time!, $e: Time!) { viewer { accounts(filter: {accountTag: $a}) {
        storage: r2StorageAdaptiveGroups(limit: 1000, filter: {datetime_geq: $s, datetime_leq: $e}) {
            max { payloadSize metadataSize } dimensions { bucketName } }
        ops: r2OperationsAdaptiveGroups(limit: 1000, filter: {datetime_geq: $s, datetime_leq: $e}) {
            sum { requests } dimensions { actionType } } } } }'
    body=$(jq -n --arg q "$query" --arg a "$CF_ACCOUNT" --arg s "$start" --arg e "$end"         '{query: $q, variables: {a: $a, s: $s, e: $e}}')
    if answer=$(curl -fsS -m 20 -H "Authorization: Bearer $CF_TOKEN" -H 'Content-Type: application/json'             -d "$body" https://api.cloudflare.com/client/v4/graphql)         && [ "$(printf '%s' "$answer" | jq '.errors | length')" = 0 ]; then
        # Class A and B as R2's pricing page lists them; deletes and aborts are free.
        usage=$(printf '%s' "$answer" | jq -r '
            .data.viewer.accounts[0] as $acc
            | ([$acc.storage[] | .max.payloadSize + .max.metadataSize] | add // 0) as $bytes
            | ["ListBuckets","PutBucket","ListObjects","PutObject","CopyObject","CompleteMultipartUpload",
               "CreateMultipartUpload","ListMultipartUploads","UploadPart","UploadPartCopy","ListParts",
               "PutBucketEncryption","PutBucketCors","PutBucketLifecycleConfiguration",
               "LifecycleStorageTierTransition"] as $a
            | ["HeadBucket","HeadObject","GetObject","UsageSummary","GetBucketEncryption",
               "GetBucketLocation","GetBucketCors","GetBucketLifecycleConfiguration"] as $b
            | ([$acc.ops[] | select(.dimensions.actionType as $t | $a | index($t)) | .sum.requests] | add // 0) as $ca
            | ([$acc.ops[] | select(.dimensions.actionType as $t | $b | index($t)) | .sum.requests] | add // 0) as $cb
            | "\($bytes) \($ca) \($cb)"')
        read -r bytes class_a class_b <<< "$usage"
        echo "$(now) R2 this month: $(( bytes / 1000000 )) MB stored, $class_a class A, $class_b class B"
        over=""
        [ "$(( bytes * 100 / 10000000000 ))" -ge "$R2_WARN_PCT" ] && over="$over storage $(( bytes / 1000000 )) MB of 10 GB;"
        [ "$(( class_a * 100 / 1000000 ))" -ge "$R2_WARN_PCT" ] && over="$over $class_a of 1.000.000 class A operations;"
        [ "$(( class_b * 100 / 10000000 ))" -ge "$R2_WARN_PCT" ] && over="$over $class_b of 10.000.000 class B operations;"
        if [ -n "$over" ]; then
            report r2-usage fail "R2 is over ${R2_WARN_PCT} % of the free tier this month:$over"
            # Usage only grows within a month: alert on the first run, not the second.
            report r2-usage fail "R2 is over ${R2_WARN_PCT} % of the free tier this month:$over"
        else
            report r2-usage ok ""
        fi
    else
        echo "$(now) R2 usage: Cloudflare's analytics API refused or failed" >&2
    fi
fi

# 7. Every published picture is on the CDN: once an hour, for each emote (search) and cosmetic the API
# publishes, one HEAD on https://cdn.cyex.tv, as a visitor's browser asks for it, and one on tv-cdn
# itself. Cloudflare answers the first from its cache for up to a year, so only the second says whether
# the file is still on this server. Then one request for a file nobody has, which Cloudflare has to
# pass on, times the way back to tv-cdn through the tunnel: every first view of a file pays it.
# Needs jq. Paced under tv-cdn's per-visitor limit.
CDN_PROBE_MAX="${CYEXTV_CDN_PROBE_MAX:-2000}"
CDN_MISS_MAX="${CYEXTV_CDN_MISS_MAX:-3}"
API_URL="${CYEXTV_API_URL:-http://127.0.0.1:8080}"
CDN_ORIGIN="${CYEXTV_CDN_ORIGIN:-http://127.0.0.1:8083}"
status() { curl -s -o /dev/null -I -m 15 -w '%{http_code}' "$1"; }
if ! command -v jq > /dev/null; then
    echo "$(now) CDN files: install jq (apt install jq) for this check" >&2
elif hourly cdn-files-last; then
    list="$STATE/cdn-files.txt"
    page=1
    listed=ok
    : > "$list" || listed=fail
    while :; do
        body=$(jq -nc --argjson p "$page" '{query: "query($p: Int!) { searchEmotes(query: \"\", page: $p, perPage: 100) { total items { name host files { name } } } }", variables: {p: $p}}')
        answer=$(curl -fsS -m 20 -H 'Content-Type: application/json' -d "$body" "$API_URL/v1/gql") || { listed=fail; break; }
        # GraphQL answers a query it refuses with 200 and `errors`.
        printf '%s' "$answer" | jq -e '(.errors | length) == 0 and (.data.searchEmotes.items | type) == "array"' > /dev/null \
            || { listed=fail; break; }
        printf '%s' "$answer" | jq -r '.data.searchEmotes.items[] | . as $e | "\($e.host)/\($e.files[0].name) emote \($e.name)"' >> "$list" \
            || { listed=fail; break; }
        got=$(printf '%s' "$answer" | jq '.data.searchEmotes.items | length')
        total=$(printf '%s' "$answer" | jq '.data.searchEmotes.total')
        [ "$got" -lt 100 ] || [ "$(( page * 100 ))" -ge "$total" ] || [ "$(( page * 100 ))" -ge "$CDN_PROBE_MAX" ] && break
        page=$(( page + 1 ))
    done
    if cosmetics=$(curl -fsS -m 20 "$API_URL/v1/cosmetics"); then
        printf '%s' "$cosmetics" | jq -r '(.badges[] | "\(.image.files[0].url) badge \(.name)"), (.paints[] | select(.image != null) | "\(.image.files[0].url) paint \(.name)")' >> "$list" \
            || listed=fail
    else
        listed=fail
    fi
    if [ "$listed" = fail ]; then
        report cdn-files fail "the API didn't list its emotes or cosmetics ($API_URL)"
    else
        missing=""
        count=0
        checked=0
        gone=""
        gone_count=0
        while read -r url kind name; do
            case "$url" in https://*) ;; *) continue ;; esac
            [ "$checked" -ge "$CDN_PROBE_MAX" ] && break
            checked=$(( checked + 1 ))
            code=$(status "$url")
            if [ "$code" != 200 ]; then
                count=$(( count + 1 ))
                [ "$count" -le 5 ] && missing="$missing $kind \"$name\" ($code);"
            fi
            # A server that keeps its pictures on R2 has no tv-cdn to ask.
            if [ -e "$ENV_DIR/s3.env" ]; then
                code=$(status "$CDN_ORIGIN/${url#https://*/}")
                if [ "$code" != 200 ]; then
                    gone_count=$(( gone_count + 1 ))
                    [ "$gone_count" -le 5 ] && gone="$gone $kind \"$name\" ($code);"
                fi
            fi
            sleep 0.15
        done < "$list"
        echo "$(now) CDN files: $checked checked, $count missing, $gone_count not on this server"
        if [ "$count" -gt 0 ]; then
            report cdn-files fail "$count of $checked published pictures aren't on the CDN:$missing"
        else
            report cdn-files ok ""
        fi
        # The way back to the origin, past the edge cache: "not found" for a file nobody has, and fast.
        nobody=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
        read -r code ttfb <<< "$(curl -s -o /dev/null -m 30 -w '%{http_code} %{time_starttransfer}' "$cdn_url/emotes/$nobody/1x.webp")"
        echo "$(now) CDN origin: $code after ${ttfb}s on a cache miss"
        origin=""
        [ "$gone_count" -gt 0 ] && origin="$gone_count of $checked published pictures aren't on this server any more:$gone "
        if [ "$code" != 404 ]; then
            origin="${origin}Cloudflare got ${code:-nothing} for a file nobody has (want 404): tv-cdn or the tunnel is down"
        elif awk -v t="$ttfb" -v max="$CDN_MISS_MAX" 'BEGIN { exit !(t == 0 || t > max) }'; then
            origin="${origin}a file the edge doesn't hold yet took ${ttfb}s to start (more than ${CDN_MISS_MAX}s): tv-cdn or the tunnel is slow"
        fi
        if [ -n "$origin" ]; then report cdn-origin fail "$origin"; else report cdn-origin ok ""; fi
    fi
fi
