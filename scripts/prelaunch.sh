#!/usr/bin/env bash
# Pre-launch check: runs through docs/launch.md on the server and says what still fails.
# Run it on the server, from the infra checkout, as the admin user (in the docker group):
#   scripts/prelaunch.sh                     every check
#   scripts/prelaunch.sh --send-test-alert   the same, and posts one test message to the alert webhook
# Every line is PASS, FAIL, WARN (works, but worth a look) or SKIP (couldn't check, and why).
# It changes nothing on the server and prints names, never values: no secrets, no addresses.
# Exit 1 if anything failed. Run it again after each fix; when it ends in "0 failed", tick
# docs/launch.md. A few boxes need a person (real sign-ins, a real purchase): they are listed last.
set -uo pipefail

INFRA="$(cd "$(dirname "$0")/.." && pwd)"
ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
API="${API:-https://api.cyex.tv}"
SITE="${SITE:-https://cyex.tv}"
CDN="${CDN:-https://cdn.cyex.tv}"
MEDIA="${MEDIA:-https://media.cyex.tv}"
BACKUP_DIR="${CYEXTV_BACKUP_DIR:-/var/backups/cyextv}"
CHECK_LOG="${CYEXTV_CHECK_LOG:-/var/log/cyextv-check.log}"
TEST_ALERT=0
[ "${1:-}" = "--send-test-alert" ] && TEST_ALERT=1

failed=0
warned=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; failed=$((failed + 1)); }
warn() { echo "WARN  $1"; warned=$((warned + 1)); }
skip() { echo "SKIP  $1"; }
section() { echo; echo "== $1"; }
has() { command -v "$1" > /dev/null 2>&1; }
code() { curl -s -o /dev/null -m 15 -w '%{http_code}' "$@"; }

# value FILE NAME: the last assignment of NAME in an env file, quotes stripped (never printed).
value() {
    [ -r "$ENV_DIR/$1" ] || return 1
    sed -n "s/^[[:space:]]*$2=//p" "$ENV_DIR/$1" | tail -n 1 | sed 's/^"\(.*\)"$/\1/; s/^'"'"'\(.*\)'"'"'$/\1/'
}

# The folder of the pictures (CYEXTV_CDN_DATA is its older name), and where the checks keep their state.
CDN_DATA="${CDN_DATA_DIR:-$(value compose.env CDN_DATA_DIR)}"
CDN_DATA="${CDN_DATA:-${CYEXTV_CDN_DATA:-$(value backup.env CYEXTV_CDN_DATA)}}"
CDN_DATA="${CDN_DATA:-/srv/cyex-tv/cdn/data}"
CHECK_STATE="${CYEXTV_CHECK_STATE:-$(value check.env CYEXTV_CHECK_STATE)}"
CHECK_STATE="${CHECK_STATE:-/var/lib/cyextv-check}"

# Every scheduled job on the host we can read: this user's crontab, root's (with sudo -n), cron.d
# and systemd timers. Used to see that the backup, the CDN copy and the alerts are scheduled.
schedules() {
    crontab -l 2> /dev/null
    sudo -n crontab -l -u root 2> /dev/null
    cat /etc/crontab /etc/cron.d/* 2> /dev/null
    if has systemctl; then
        for unit in $(systemctl list-timers --all --no-legend 2> /dev/null | grep -oE '[^ ]+\.service'); do
            systemctl cat "$unit" 2> /dev/null
        done
    fi
}
SCHEDULES="$(schedules)"
scheduled() { printf '%s\n' "$SCHEDULES" | grep -v '^[[:space:]]*#' | grep -q -- "$1"; }

age_hours() { echo $(( ($(date +%s) - $(stat -c %Y "$1")) / 3600 )); }

section "The stack"
if ! has docker; then
    fail "docker isn't installed or not on PATH"
else
    services="tv-db api events worker web"
    [ ! -e "$ENV_DIR/s3.env" ] || services="$services tv-s3 tv-cdn"
    [ ! -e "$ENV_DIR/media-worker.env" ] || services="$services tv-media-worker"
    for svc in $services; do
        id=$(docker ps -q --filter label=com.docker.compose.project=cyex-tv \
            --filter "label=com.docker.compose.service=$svc" 2> /dev/null | head -n 1)
        if [ -z "$id" ]; then
            fail "$svc isn't running"
            continue
        fi
        health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2> /dev/null)
        restarts=$(docker inspect -f '{{.RestartCount}}' "$id" 2> /dev/null)
        mem=$(docker inspect -f '{{.HostConfig.Memory}}' "$id" 2> /dev/null)
        case "$health" in
            healthy | none) pass "$svc is running" ;;
            *) fail "$svc is running but its health check says $health" ;;
        esac
        [ "${restarts:-0}" -gt 3 ] && warn "$svc has restarted $restarts times (docker logs it)"
        [ "${mem:-0}" = 0 ] && warn "$svc has no memory limit"
    done
fi

for check in "api 8080 /health/ready" "events 8081 /health" "web 8082 /developers"; do
    set -- $check
    [ "$(code "http://127.0.0.1:$2$3")" = 200 ] && pass "$1 answers on 127.0.0.1:$2$3" \
        || fail "$1 doesn't answer on 127.0.0.1:$2$3"
done

section "Nothing answers on the server's own address (owner-steps: Hardening 1)"
if has ss; then
    open=$(ss -ltnH 2> /dev/null | awk '{print $4}' \
        | grep -E '^(0\.0\.0\.0|\*|\[::\]):(80|443|3000|5432|7070|808[0-3]|9000|9100)$' || true)
    if [ -n "$open" ]; then
        fail "these ports listen on every address, not just 127.0.0.1: $(echo $open)"
    else
        pass "the stack's ports listen on 127.0.0.1 only"
    fi
else
    skip "listening ports (ss isn't installed)"
fi
if has ufw && ufw_out=$(sudo -n ufw status verbose 2> /dev/null); then
    if printf '%s' "$ufw_out" | grep -q 'Status: active' && printf '%s' "$ufw_out" | grep -q 'deny (incoming)'; then
        pass "ufw is on and denies incoming by default"
    else
        fail "ufw is off or doesn't deny incoming by default (sudo ufw default deny incoming)"
    fi
else
    skip "ufw (needs ufw and sudo without a password; check by hand: sudo ufw status verbose)"
fi

# Our public address, as Cloudflare sees it: kept in a variable, never printed.
own_ip=$(curl -4 -s -m 10 https://www.cloudflare.com/cdn-cgi/trace 2> /dev/null | sed -n 's/^ip=//p')
lookup() {
    if has dig; then dig +short A "$1"; dig +short AAAA "$1"
    else getent ahosts "$1" | awk '{print $1}' | sort -u
    fi
}
# Cloudflare's published ranges (https://www.cloudflare.com/ips/), as of 2026/12. Its DNS also hands
# out 188.114.96.0/20 and 2a06:98c1::/29, not just the three ranges owner-steps names.
CF_V4="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18
190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13
104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
CF_V6="2400:cb00: 2606:4700: 2803:f800: 2405:b500: 2405:8100: 2a06:98c 2c0f:f248:"
ip4_int() { local IFS=.; set -- $1; echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 )); }
cloudflare_addr() {
    local a=$1 range net bits mask p
    if [[ "$a" == *:* ]]; then
        for p in $CF_V6; do [[ "$a" == "$p"* ]] && return 0; done
        return 1
    fi
    for range in $CF_V4; do
        net=${range%/*}
        bits=${range#*/}
        mask=$(( (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
        [ $(( $(ip4_int "$a") & mask )) = $(( $(ip4_int "$net") & mask )) ] && return 0
    done
    return 1
}
for host in "${SITE#https://}" "${API#https://}" "${CDN#https://}" "www.${SITE#https://}"; do
    addrs=$(lookup "$host" | grep -E '^[0-9a-f:.]+$' || true)
    if [ -z "$addrs" ]; then
        fail "$host doesn't resolve"
        continue
    fi
    own=0
    other=0
    for a in $addrs; do
        if [ -n "$own_ip" ] && [ "$a" = "$own_ip" ]; then own=$((own + 1))
        elif ! cloudflare_addr "$a"; then other=$((other + 1))
        fi
    done
    if [ "$own" -gt 0 ]; then
        fail "$host resolves to the server's own address: proxy it (orange cloud) through the tunnel"
    elif [ "$other" -gt 0 ]; then
        fail "$host resolves to $other address(es) outside Cloudflare's ranges: check its DNS records"
    else
        pass "$host resolves to Cloudflare only"
    fi
done

section "Public"
[ "$(code "$API/health/ready")" = 200 ] && pass "$API/health/ready" || fail "$API/health/ready (want 200)"
[ "$(code "$SITE/")" = 200 ] && pass "$SITE/" || fail "$SITE/ (want 200)"
for page in terms privacy guidelines takedowns help; do
    [ "$(code "$SITE/$page")" = 200 ] && pass "$SITE/$page" || fail "$SITE/$page (want 200)"
done
# The original of a listed emote: it exists, so "not found" means closed and not just missing.
sha=$(curl -s -m 15 -H 'Content-Type: application/json' \
    -d '{"query":"{ searchEmotes(query: \"\", page: 1, perPage: 1) { items { host } } }"}' "$API/v1/gql" \
    | sed -nE 's#.*/emotes/([0-9a-f]{64}).*#\1#p')
if [ -z "$sha" ]; then
    skip "whether originals are public (no emote is listed to ask for)"
else
    originals=$(code -I "$CDN/originals/$sha")
    case "$originals" in
        403 | 404) pass "originals aren't public on the CDN ($originals)" ;;
        *) fail "$CDN/originals/<a listed emote> answered $originals (want 403 or 404: docs/self-hosted-cdn.md)" ;;
    esac
fi
if [ -e "$ENV_DIR/media-worker.env" ]; then
    # One rule in Cloudflare is all that keeps uploads nobody has checked private.
    [ "$(code "$MEDIA/uploads/test")" = 403 ] && pass "raw offline screen uploads aren't public" \
        || fail "$MEDIA/uploads/test isn't blocked (want 403: docs/offline-screens.md, step 2)"
fi
headers=$(curl -sI -m 15 "$SITE/developers" | tr 'A-Z' 'a-z')
for h in strict-transport-security x-content-type-options content-security-policy x-frame-options referrer-policy; do
    printf '%s' "$headers" | grep -q "^$h:" && pass "$SITE sends $h" || fail "$SITE doesn't send $h (owner-steps: security headers)"
done
curl -sI -m 15 "$CDN/emotes/health-probe" | tr 'A-Z' 'a-z' | grep -q '^x-content-type-options: nosniff' \
    && pass "$CDN sends nosniff" || fail "$CDN doesn't send nosniff (owner-steps: Hardening 2)"

section "Settings (names only, no values)"
if [ -x "$INFRA/scripts/preflight.sh" ] || [ -r "$INFRA/scripts/preflight.sh" ]; then
    if out=$(bash "$INFRA/scripts/preflight.sh" "$ENV_DIR" 2>&1); then
        pass "preflight: every required value is set"
    else
        fail "preflight found missing values:"
    fi
    printf '%s\n' "$out" | grep -E '^(MISSING|optional|note|FATAL)' | awk '!seen[$0]++' | sed 's/^/      /'
fi
if [ -r "$ENV_DIR/api.env" ]; then
    # The compose file sets this one, not api.env: ask the running container.
    api_id=$(docker ps -q --filter label=com.docker.compose.project=cyex-tv --filter label=com.docker.compose.service=api 2> /dev/null | head -n 1)
    if [ -z "$api_id" ]; then
        skip "where the api takes the visitor's address from (it isn't running)"
    elif docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$api_id" 2> /dev/null | grep -qx 'CYEX_TV_TRUST_CLOUDFLARE=true'; then
        pass "the api takes the visitor's address from Cloudflare (rate limits per visitor)"
    else
        fail "the api runs without CYEX_TV_TRUST_CLOUDFLARE=true, so rate limits count every visitor as Cloudflare"
    fi
    [ -n "$(value api.env CYEX_TV_OWNER_IDS)" ] && pass "the owner is set" || fail "api.env: CYEX_TV_OWNER_IDS is empty"
    # Where new checkouts go, and whether they take real money there. Polar's environment is
    # production when it isn't set.
    provider=$(value api.env CYEX_TV_PAYMENT_PROVIDER | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    provider=${provider:-polar}
    if [ "$provider" = stripe ]; then
        api_key=$(value api.env CYEX_TV_STRIPE_SECRET_KEY)
        worker_key=$(value worker.env CYEX_TV_STRIPE_SECRET_KEY)
        if [ -z "$api_key" ] || [ -z "$(value api.env CYEX_TV_STRIPE_WEBHOOK_SECRET)" ]; then
            fail "api.env: the Stripe key or webhook secret is empty (the shop can't take payments)"
        elif [[ "$api_key" == *_test_* ]]; then
            fail "api.env: CYEX_TV_STRIPE_SECRET_KEY is a test key (payments go to the sandbox)"
        elif ! [[ "$api_key" =~ ^[rs]k_live_ ]]; then
            fail "api.env: CYEX_TV_STRIPE_SECRET_KEY isn't a live secret or restricted key"
        else
            pass "Stripe is set up with a live key"
            [[ "$api_key" != sk_* ]] \
                || printf '      note: it may do everything in the account; a restricted key is enough (platform docs/setup/owner-steps.md, Stripe)\n'
        fi
        if [ ! -r "$ENV_DIR/worker.env" ]; then
            skip "worker.env (it isn't readable)"
        elif [ -z "$worker_key" ]; then
            fail "worker.env: CYEX_TV_STRIPE_SECRET_KEY is empty (the worker can't end Stripe subscriptions)"
        elif [[ "$worker_key" == *_test_* ]]; then
            fail "worker.env: CYEX_TV_STRIPE_SECRET_KEY is a test key"
        elif [ "$worker_key" != "$api_key" ]; then
            fail "worker.env: CYEX_TV_STRIPE_SECRET_KEY isn't the one in api.env"
        else
            pass "the worker has the same live Stripe key"
        fi
        prices_missing=
        for n in MONTHLY YEARLY GIFT_MONTH GIFT_YEAR; do
            [ -n "$(value api.env "CYEX_TV_STRIPE_${n}_PRICE_ID")" ] || prices_missing="$prices_missing CYEX_TV_STRIPE_${n}_PRICE_ID"
        done
        [ -z "$prices_missing" ] && pass "the four subscription and gift prices are set" \
            || fail "api.env: empty:$prices_missing"
    elif [ "$provider" != polar ]; then
        fail "api.env: CYEX_TV_PAYMENT_PROVIDER must be polar or stripe"
    fi
    # While another provider sells, Polar still renews older subscriptions: a gap there is something to look at.
    polar_gap=fail
    [ "$provider" = polar ] || polar_gap=warn
    polar_env=$(value api.env CYEX_TV_POLAR_ENV)
    if [ -z "$(value api.env CYEX_TV_POLAR_ACCESS_TOKEN)" ] || [ -z "$(value api.env CYEX_TV_POLAR_WEBHOOK_SECRET)" ]; then
        "$polar_gap" "api.env: the Polar token or webhook secret is empty (Polar payments and renewals don't arrive)"
    elif [ -n "$polar_env" ] && [ "$polar_env" != production ]; then
        "$polar_gap" "api.env: CYEX_TV_POLAR_ENV is not production (payments go to the sandbox)"
    else
        pass "Polar is set up for production"
    fi
    if [ "$provider" = polar ]; then
        [ -n "$(value api.env CYEX_TV_POLAR_SUBSCRIPTION_PRODUCT_ID)" ] && pass "the subscription product is set" \
            || warn "api.env: CYEX_TV_POLAR_SUBSCRIPTION_PRODUCT_ID is empty (no subscriptions)"
    fi
else
    skip "api.env ($ENV_DIR/api.env isn't readable; run as a user in the docker group)"
fi

section "Backups (launch: Operations)"
# As own_backup in finish-setup.sh: with a remote set, this repo's backup is in use.
own=$(value check.env CYEXTV_BACKUP_ELSEWHERE)
case "${own%%[[:space:]#]*}" in yes | true | 1) elsewhere=1 ;; *) elsewhere=0 ;; esac
[ -z "$(value backup.env CYEXTV_BACKUP_REMOTE)" ] || elsewhere=0
if [ "$elsewhere" = 1 ]; then
    warn "the backup is your own (CYEXTV_BACKUP_ELSEWHERE in check.env), and nothing here can see it: check that it has today's database and the pictures, and that a restore works"
else
    latest=$(ls -t "$BACKUP_DIR"/cyextv-*.dump "$BACKUP_DIR"/cyextv-*.dump.age 2> /dev/null | head -n 1)
    if [ -z "$latest" ]; then
        fail "no database dump in $BACKUP_DIR: has backups/backup.sh ever run?"
    else
        h=$(age_hours "$latest")
        [ "$h" -le 26 ] && pass "the newest database dump is $h hours old" || fail "the newest database dump is $h hours old (want under 26)"
        [ "$(stat -c %s "$latest")" -gt 10000 ] || fail "the newest dump is under 10 KB: it's probably empty"
    fi
    scheduled "backups/backup.sh" && pass "the nightly backup is scheduled" || fail "backups/backup.sh isn't in any crontab or timer"
    # Written by the last run in which the dump, its copy and the pictures' copy all worked.
    complete=$(cat "$CHECK_STATE/backup-ok" 2> /dev/null)
    recent=0
    if ! [[ "$complete" =~ ^[0-9]+$ ]]; then
        fail "no backup was complete yet (sudo scripts/finish-setup.sh makes one)"
    else
        h=$(( ($(date +%s) - complete) / 3600 ))
        if [ "$h" -lt 26 ]; then
            recent=1
            pass "the last complete backup is $h hours old"
        else
            fail "the last complete backup is $h hours old (want under 26): /var/log/cyextv-backup.log says why"
        fi
    fi
    remote=$(value backup.env CYEXTV_BACKUP_REMOTE || true)
    [ -z "$remote" ] && remote="${CYEXTV_BACKUP_REMOTE:-}"
    # In a subshell: backup.env may carry the remote's own rclone settings.
    off_host() { (set -a; [ -r "$ENV_DIR/backup.env" ] && . "$ENV_DIR/backup.env"; rclone lsf "$@" 2> /dev/null | head -n 1); }
    if [ -z "$remote" ]; then
        fail "CYEXTV_BACKUP_REMOTE isn't set: dumps and pictures stay on this server only"
    elif has rclone; then
        if [ -n "$(off_host --files-only --include 'cyextv-*.dump.age' --max-age 26h "$remote")" ]; then
            pass "the off-host copy has a dump from the last 26 hours"
        else
            fail "the off-host copy has no encrypted dump from the last 26 hours (or rclone can't reach it)"
        fi
        if [ -n "$(off_host --files-only --include 'cyextv-*.dump' "$remote")$(off_host "$remote/cdn")" ]; then
            warn "unencrypted copies from before are still off-host (docs/backups.md, \"Plain copies from before\")"
        fi
    else
        skip "the off-host copy (rclone isn't installed for this user)"
    fi
    if [ -n "$remote" ]; then
        [ -n "$(value backup.env CYEXTV_BACKUP_AGE_RECIPIENT || true)" ] && pass "dumps are encrypted before they leave" \
            || fail "CYEXTV_BACKUP_AGE_RECIPIENT isn't set: no dump leaves this server (sudo scripts/finish-setup.sh)"
    fi
    if [ -e "$ENV_DIR/s3.env" ] || [ -d "$CDN_DATA" ]; then
        if [ ! -d "$CDN_DATA" ]; then
            fail "there is no $CDN_DATA: write CDN_DATA_DIR=<the folder of the pictures> into compose.env"
        elif [ -n "$remote" ] && [ "$recent" = 1 ]; then
            pass "the pictures (this server has the only copy of the originals) were copied off it, encrypted"
        else
            fail "the pictures in $CDN_DATA have no fresh copy off this server: it has the only one of every original (docs/backups.md)"
        fi
    else
        skip "the pictures' folder (no s3.env and no $CDN_DATA: R2 instead of the self-hosted CDN?)"
    fi
    last_restore=$(grep -oE '^\| *20[0-9]{2}[-/][0-9]{2}[-/][0-9]{2}' "$INFRA/docs/restores.md" 2> /dev/null | tail -n 1 | tr -dc '0-9-/')
    if [ -z "$last_restore" ]; then
        fail "no restore test is logged in docs/restores.md (run backups/restore-test.sh, then add the row)"
    else
        days=$(( ($(date +%s) - $(date -d "${last_restore//\//-}" +%s 2> /dev/null || date +%s)) / 86400 ))
        [ "$days" -le 90 ] && pass "the last restore test was $last_restore" || warn "the last restore test was $last_restore, $days days ago"
    fi
fi

section "Alerts (launch: Operations)"
scheduled "monitoring/check.sh" && pass "monitoring/check.sh is scheduled" || fail "monitoring/check.sh isn't in any crontab or timer (docs/monitoring.md)"
if [ -f "$CHECK_LOG" ]; then
    m=$(( ($(date +%s) - $(stat -c %Y "$CHECK_LOG")) / 60 ))
    [ "$m" -le 15 ] && pass "the checks ran $m minutes ago" || fail "the checks last wrote their log $m minutes ago (every 5 expected)"
    recent=$(tail -n 200 "$CHECK_LOG" | grep -c 'FAILING' || true)
    [ "$recent" -gt 0 ] && warn "$recent FAILING lines in the last 200 of $CHECK_LOG"
else
    skip "the checks' log ($CHECK_LOG doesn't exist or isn't readable)"
fi
webhook=$(value check.env CYEXTV_ALERT_WEBHOOK || true)
if [ -z "$webhook" ]; then
    fail "CYEXTV_ALERT_WEBHOOK isn't set: alerts only go to a log nobody reads"
elif [ "$TEST_ALERT" = 1 ]; then
    if curl -fsS -m 10 -H 'Content-Type: application/json' \
        -d '{"content":"cyex.tv: test alert from scripts/prelaunch.sh. If you can read this, alerts reach you."}' \
        "$webhook" > /dev/null 2>&1; then
        pass "a test alert was sent: check that it arrived"
    else
        fail "the webhook refused the test alert"
    fi
else
    pass "an alert webhook is set (add --send-test-alert to send one)"
fi

section "Host"
used=$(df --output=pcent /var/lib/docker 2> /dev/null | tail -n 1 | tr -dc '0-9')
[ -z "$used" ] && skip "disk use" || { [ "$used" -lt 70 ] && pass "the disk is $used % full" || warn "the disk is $used % full (alert at 80)"; }
if [ -r /var/run/reboot-required ]; then warn "the server wants a reboot (security updates)"; fi
if has unattended-upgrade || [ -f /etc/apt/apt.conf.d/20auto-upgrades ]; then
    pass "automatic security updates are installed"
else
    warn "no unattended-upgrades: security updates need doing by hand"
fi

section "For a person (this script can't do them)"
cat << 'EOF'
TODO  sign in with a fresh real Twitch and a fresh real Kick account, link both, upload an emote, add it to a set, see it in chat
TODO  buy one single item, gift one, check out a cart, then refund one, all with real Stripe
TODO  from another machine: the curl lines in owner-steps "Hardening 1d" all fail (the origin answers nothing directly)
TODO  the review queue, reports and takedown contact are watched during launch
EOF

echo
echo "$failed failed, $warned to look at"
[ "$failed" = 0 ]
