#!/usr/bin/env bash
# Checks the env files before a start: every required value set, no placeholders left, the
# database password the same everywhere, the R2 keys and the payment
# providers' keys the same for api and worker.
#   scripts/preflight.sh [dir]     (default $CYEXTV_ENV_DIR, else /srv/cyex-tv/infra/env)
#   scripts/preflight.sh --git-only   just the "no env file is tracked by git" check
# Prints the names of what's wrong, never the values. Exit 1 if anything required is missing.
set -uo pipefail
INFRA="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
warn=0

# The real env files sit inside this git checkout (env/). Anything tracked there other than the
# examples and the README is a secret about to be committed: fail loudly.
tracked=$(git -c safe.directory="$INFRA" -C "$INFRA" ls-files env/ 2>/dev/null | grep -vE '^env/(README\.md|[^/]+\.example)$' || true)
if [ -n "$tracked" ]; then
    echo "FATAL    git tracks files in env/ that aren't examples (secrets in the repo?):" >&2
    echo "$tracked" | sed 's/^/           /' >&2
    echo "         remove them with: git rm --cached <file>, and rotate the secrets they held" >&2
    fail=1
fi
if [ "${1:-}" = "--git-only" ]; then exit "$fail"; fi
DIR="${1:-${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}}"

bad() { echo "MISSING  $1"; fail=1; }
soft() { echo "optional $1"; warn=1; }

# value FILE NAME: the last assignment of NAME in FILE, quotes stripped.
value() {
    [ -r "$DIR/$1" ] || return 1
    sed -n "s/^[[:space:]]*$2=//p" "$DIR/$1" | tail -n 1 | sed 's/^"\(.*\)"$/\1/; s/^'"'"'\(.*\)'"'"'$/\1/'
}

# need FILE NAME [WHY]
need() {
    local file=$1 name=$2 why="${3:+ ($3)}" v
    if [ ! -r "$DIR/$file" ]; then bad "$file (the file itself)"; return; fi
    v=$(value "$file" "$name")
    if [ -z "$v" ]; then bad "$file: $name$why"
    elif [[ "$v" == *"<"* ]]; then bad "$file: $name still has a <placeholder>"
    fi
}

for f in db.env api.env events.env worker.env; do
    [ -r "$DIR/$f" ] || bad "$f (the file itself)"
done

need db.env POSTGRES_DB
need db.env POSTGRES_USER
need db.env POSTGRES_PASSWORD
for f in api.env events.env worker.env; do need "$f" CYEX_TV_DATABASE_URL; done
for n in CYEX_TV_TWITCH_CLIENT_ID CYEX_TV_TWITCH_CLIENT_SECRET CYEX_TV_KICK_CLIENT_ID \
    CYEX_TV_KICK_CLIENT_SECRET CYEX_TV_OWNER_IDS; do
    need api.env "$n"
done
for f in api.env worker.env; do
    for n in CYEX_TV_S3_ENDPOINT CYEX_TV_S3_BUCKET CYEX_TV_S3_ACCESS_KEY_ID \
        CYEX_TV_S3_SECRET_ACCESS_KEY; do
        need "$f" "$n"
    done
done

# The database URLs carry the same user, password and database as db.env, or the services' own role
# with one password everywhere (docs/database-role.md).
if [ -r "$DIR/db.env" ]; then
    db=$(value db.env POSTGRES_DB)
    super="postgres://$(value db.env POSTGRES_USER):$(value db.env POSTGRES_PASSWORD)@tv-db:5432/$db"
    own=""
    supers=""
    for f in api.env events.env worker.env; do
        [ -r "$DIR/$f" ] || continue
        url=$(value "$f" CYEX_TV_DATABASE_URL)
        if [ "$url" = "$super" ]; then
            supers="$supers $f"
        elif [[ "$url" == "postgres://cyextv_app:"?*"@tv-db:5432/$db" ]]; then
            [ -z "$own" ] || [ "$own" = "$url" ] \
                || bad "$f: CYEX_TV_DATABASE_URL has another password for cyextv_app than the files before it"
            own=$url
        else
            bad "$f: CYEX_TV_DATABASE_URL doesn't match db.env (user, password, host tv-db, database)"
        fi
    done
    [ -z "$own" ] || [ -z "$supers" ] || soft "still connecting as the Postgres superuser:$supers (docs/database-role.md, step 5)"
fi

# api and worker write to the same bucket with the same key.
for n in CYEX_TV_S3_ENDPOINT CYEX_TV_S3_BUCKET CYEX_TV_S3_ACCESS_KEY_ID CYEX_TV_S3_SECRET_ACCESS_KEY; do
    a=$(value api.env "$n"); w=$(value worker.env "$n")
    [ -n "$a" ] && [ -n "$w" ] && [ "$a" != "$w" ] && bad "api.env and worker.env differ in $n"
done

# The api only queues the end of a subscription; the worker carries it out at Polar or
# Stripe, whichever the person pays through, also when new payments go to the other one.
polar=$(value api.env CYEX_TV_POLAR_ACCESS_TOKEN)
if [ -n "$polar" ]; then
    [ "$(value worker.env CYEX_TV_POLAR_ACCESS_TOKEN)" = "$polar" ] \
        || bad "worker.env: CYEX_TV_POLAR_ACCESS_TOKEN has to be the one in api.env, copy that line over (without it, trials promised to end and deleted accounts renew)"
    a=$(value api.env CYEX_TV_POLAR_ENV); w=$(value worker.env CYEX_TV_POLAR_ENV)
    [ "${a:-production}" = "${w:-production}" ] || bad "api.env and worker.env differ in CYEX_TV_POLAR_ENV"
fi
stripe=$(value api.env CYEX_TV_STRIPE_SECRET_KEY)
if [ -n "$stripe" ]; then
    [ "$(value worker.env CYEX_TV_STRIPE_SECRET_KEY)" = "$stripe" ] \
        || bad "worker.env: CYEX_TV_STRIPE_SECRET_KEY has to be the one in api.env, copy that line over (without it, trials promised to end and deleted accounts renew)"
    [[ "$stripe" != *_test_* ]] || soft "api.env: CYEX_TV_STRIPE_SECRET_KEY is a test key (payments go to the sandbox)"
    # Copied from the wrong line, Stripe refuses every call: shown before the start, not at the till.
    [[ "$stripe" =~ ^[rs]k_(live|test)_ ]] \
        || bad "api.env: CYEX_TV_STRIPE_SECRET_KEY isn't a secret or restricted key (the publishable one doesn't work here)"
    # Also while Polar sells: renewals, refunds and disputes of Stripe's subscribers come by webhook.
    need api.env CYEX_TV_STRIPE_WEBHOOK_SECRET "without it nobody who pays through Stripe gets their next month"
    hook=$(value api.env CYEX_TV_STRIPE_WEBHOOK_SECRET)
    [ -z "$hook" ] || [[ "$hook" == *"<"* ]] || [[ "$hook" == whsec_* ]] \
        || bad "api.env: CYEX_TV_STRIPE_WEBHOOK_SECRET isn't a webhook's signing secret"
fi

endpoint=$(value api.env CYEX_TV_S3_ENDPOINT)
[ -z "$endpoint" ] || [[ "$endpoint" =~ ^http://tv-s3:7070/?$ ]] \
    || [[ "$endpoint" =~ ^https://[0-9a-f]{32}\.r2\.cloudflarestorage\.com/?$ ]] \
    || bad "api.env: CYEX_TV_S3_ENDPOINT isn't http://tv-s3:7070 (self-hosted) or https://<32 hex account id>.r2.cloudflarestorage.com"
selfhosted=0
[[ "$endpoint" =~ ^http://tv-s3:7070/?$ ]] && selfhosted=1

# The self-hosted CDN has its own root keys, and they are the keys the api and worker use.
if [ "$selfhosted" = 1 ]; then
    need s3.env ROOT_ACCESS_KEY
    need s3.env ROOT_SECRET_KEY
    [ "$(value s3.env ROOT_ACCESS_KEY)" = "$(value api.env CYEX_TV_S3_ACCESS_KEY_ID)" ] \
        || bad "s3.env ROOT_ACCESS_KEY differs from api.env CYEX_TV_S3_ACCESS_KEY_ID"
    [ "$(value s3.env ROOT_SECRET_KEY)" = "$(value api.env CYEX_TV_S3_SECRET_ACCESS_KEY)" ] \
        || bad "s3.env ROOT_SECRET_KEY differs from api.env CYEX_TV_S3_SECRET_ACCESS_KEY"
    # versitygw only takes requests signed for its own region.
    for f in api.env worker.env; do
        [ "$(value $f CYEX_TV_S3_REGION)" = us-east-1 ] \
            || bad "$f: CYEX_TV_S3_REGION must be us-east-1 for tv-s3 (it is '$(value $f CYEX_TV_S3_REGION)')"
    done
fi

# Offline screens (docs/offline-screens.md) are optional: checked once media-worker.env exists or
# api.env names their bucket. Both files carry the same values, or api.env has none of them: then
# they are switched off, and the media worker only goes on deleting.
media=(CYEX_TV_MEDIA_S3_ENDPOINT CYEX_TV_MEDIA_S3_BUCKET CYEX_TV_MEDIA_S3_ACCESS_KEY_ID
    CYEX_TV_MEDIA_S3_SECRET_ACCESS_KEY CYEX_TV_MEDIA_URL)
in_api=""
for n in "${media[@]}"; do in_api="$in_api$(value api.env "$n")"; done
if [ -e "$DIR/media-worker.env" ] && [ -z "$in_api" ]; then
    for n in CYEX_TV_DATABASE_URL "${media[@]}"; do need media-worker.env "$n"; done
    soft "api.env: CYEX_TV_MEDIA_... (offline screens are switched off; the media worker only deletes them)"
elif [ -e "$DIR/media-worker.env" ] || [ -n "$(value api.env CYEX_TV_MEDIA_S3_BUCKET)" ]; then
    need media-worker.env CYEX_TV_DATABASE_URL
    [ "$(value media-worker.env CYEX_TV_DATABASE_URL)" = "$(value worker.env CYEX_TV_DATABASE_URL)" ] \
        || bad "media-worker.env: CYEX_TV_DATABASE_URL differs from worker.env"
    for n in "${media[@]}"; do
        need api.env "$n"
        need media-worker.env "$n"
        [ "$(value api.env "$n")" = "$(value media-worker.env "$n")" ] \
            || bad "api.env and media-worker.env differ in $n"
    done
    [[ "$(value api.env CYEX_TV_MEDIA_S3_ENDPOINT)" =~ ^https://[0-9a-f]{32}(\.eu)?\.r2\.cloudflarestorage\.com/?$ ]] \
        || bad "api.env: CYEX_TV_MEDIA_S3_ENDPOINT isn't https://<32 hex account id>.r2.cloudflarestorage.com"
fi
# Who takes new payments: polar (also when empty) or stripe, read as the api reads it. Selling
# through Stripe needs its key and webhook secret; the api doesn't start without them.
provider=$(value api.env CYEX_TV_PAYMENT_PROVIDER | tr -d '[:space:]' | tr 'A-Z' 'a-z')
case "${provider:-polar}" in
    stripe)
        need api.env CYEX_TV_STRIPE_SECRET_KEY
        [ -n "$stripe" ] || need api.env CYEX_TV_STRIPE_WEBHOOK_SECRET
        for n in MONTHLY YEARLY GIFT_MONTH GIFT_YEAR; do
            [ -n "$(value api.env "CYEX_TV_STRIPE_${n}_PRICE_ID")" ] \
                || soft "api.env: CYEX_TV_STRIPE_${n}_PRICE_ID (that subscription or gift can't be bought)"
        done
        ;;
    polar) ;;
    *) bad "api.env: CYEX_TV_PAYMENT_PROVIDER must be polar or stripe" ;;
esac
case "$(value worker.env CYEX_TV_PAYMENT_PROVIDER | tr -d '[:space:]' | tr 'A-Z' 'a-z')" in
    "" | polar | stripe) ;;
    *) bad "worker.env: CYEX_TV_PAYMENT_PROVIDER must be polar or stripe" ;;
esac
# A Stripe price that is set is a price, and each sells one thing: the api and the worker don't start
# otherwise, whoever takes the payments.
for f in api.env worker.env; do
    seen=()
    for n in MONTHLY YEARLY GIFT_MONTH GIFT_YEAR; do
        n="CYEX_TV_STRIPE_${n}_PRICE_ID"
        v=$(value "$f" "$n" | tr -d '[:space:]')
        [ -n "$v" ] || continue
        [[ "$v" == price_* ]] || bad "$f: $n isn't a price ID (price_...): open the product in Stripe and copy its price"
        for s in "${seen[@]}"; do
            [ "${s#* }" != "$v" ] || bad "$f: $n is the same price as ${s%% *}; each needs its own"
        done
        seen+=("$n $v")
    done
    case "$(value "$f" CYEX_TV_STRIPE_MANAGED_PAYMENTS | tr -d '[:space:]')" in
        "" | true | false) ;;
        *) bad "$f: CYEX_TV_STRIPE_MANAGED_PAYMENTS must be true or false" ;;
    esac
done
# Settings nothing reads any more: worth a note, never a reason to stop.
unused=""
for f in api.env worker.env; do
    [ -r "$DIR/$f" ] || continue
    names=$(sed -n 's/^[[:space:]]*\(CYEX_TV_PADDLE_[A-Z0-9_]*\)=.*/\1/p' "$DIR/$f" | sort -u | tr '\n' ' ')
    [ -z "$names" ] || unused="$unused $f: ${names% }"
done
[ -z "$unused" ] || echo "note     no longer used, these lines can be deleted:$unused"
owners=$(value api.env CYEX_TV_OWNER_IDS)
[ -z "$owners" ] || [[ "$owners" =~ ^((twitch|kick):[0-9]+|[0-9A-Z]{26})(,((twitch|kick):[0-9]+|[0-9A-Z]{26}))*$ ]] \
    || bad "api.env: CYEX_TV_OWNER_IDS isn't twitch:<id>,kick:<id>"

# Cloudflare keeps what cdn.cyex.tv and media.cyex.tv served: a worker without these deletes a removed
# picture here and leaves that copy.
for f in worker.env media-worker.env; do
    [ -e "$DIR/$f" ] || continue
    for n in CYEX_TV_CLOUDFLARE_ZONE_ID CYEX_TV_CLOUDFLARE_PURGE_TOKEN; do
        need "$f" "$n" "without it removed pictures stay in Cloudflare's cache for up to a year; where to get it: platform docs/setup/owner-steps.md, \"6. The purge token\""
    done
done

# The api runs without them, only less promptly.
[ -n "$(value api.env CYEX_TV_CLOUDFLARE_ZONE_ID)" ] && [ -n "$(value api.env CYEX_TV_CLOUDFLARE_PURGE_TOKEN)" ] \
    || soft "api.env: CYEX_TV_CLOUDFLARE_ZONE_ID and CYEX_TV_CLOUDFLARE_PURGE_TOKEN, the same as in worker.env (without both, a changed set or a removed emote can stay in Cloudflare's copy of the API's answers for a minute or two)"

# Optional, but say so.
[ -r "$DIR/check.env" ] && [ -n "$(value check.env CYEXTV_ALERT_WEBHOOK)" ] \
    || soft "check.env: CYEXTV_ALERT_WEBHOOK (alerts only go to the log)"

# Off-host copies are encrypted or not made (docs/backups.md).
if [ -n "$(value backup.env CYEXTV_BACKUP_REMOTE)" ]; then
    [ -n "$(value backup.env CYEXTV_BACKUP_AGE_RECIPIENT)" ] \
        || soft "backup.env: CYEXTV_BACKUP_AGE_RECIPIENT (without it no dump leaves this server: sudo scripts/finish-setup.sh)"
    [ ! -e "$DIR/s3.env" ] || [ -n "$(value backup.env CYEXTV_BACKUP_CRYPT_REMOTE)" ] \
        || soft "backup.env: CYEXTV_BACKUP_CRYPT_REMOTE (without it the pictures aren't copied off this server: sudo scripts/finish-setup.sh)"
fi

# Secrets readable by everyone are a mistake.
for f in "$DIR"/*.env; do
    [ -e "$f" ] || continue
    perms=$(stat -c '%a' "$f" 2>/dev/null || echo 600)
    [ "${perms: -1}" = 0 ] || bad "$(basename "$f") is readable by everyone (chmod 640)"
done

if [ "$fail" = 0 ]; then
    echo "preflight: ok$([ "$warn" = 1 ] && echo ', with optional values missing (above)')"
else
    echo "preflight: fix the MISSING lines above, then run it again"
fi
exit "$fail"
