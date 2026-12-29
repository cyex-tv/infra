#!/usr/bin/env bash
# Finishes a running server for launch (docs/launch.md): what scripts/prelaunch.sh reports as
# missing and a script can put right. Safe to run again: it only adds what isn't there.
#   sudo scripts/finish-setup.sh
#   1. copies the storage settings (CYEX_TV_S3_*) that api.env lacks from worker.env
#   2. makes the env files readable by root and the docker group only
#   3. restarts the api if it runs without them, and puts the old api.env back if it doesn't come up
#   4. asks for an alert webhook and a place for off-host backups (Enter skips either one), or notes that
#      a backup of your own runs elsewhere: then 5, the nightly backup and 7 are left out
#   5. makes the two keys those backups are encrypted with, or takes the ones you have (docs/backups.md)
#   6. schedules the nightly backup and the 5-minute check
#   7. makes a backup now and restores it into a throwaway database
#   8. runs scripts/prelaunch.sh
# Values typed here are hidden, go only into the env files and are never printed. The two backup keys
# are shown once, on the screen only: they belong in your password manager.
set -euo pipefail

INFRA="$(cd "$(dirname "$0")/.." && pwd)"
ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
export CYEXTV_ENV_DIR="$ENV_DIR"
BACKUP_DIR="${CYEXTV_BACKUP_DIR:-/var/backups/cyextv}"
STATE_DIR="${CYEXTV_CHECK_STATE:-/var/lib/cyextv-check}"
LOG_DIR="${CYEXTV_LOG_DIR:-/var/log}"
SAVE_DIR="${CYEXTV_SAVE_DIR:-/root/cyextv-env-before}"
API_READY="${CYEXTV_API_READY:-http://127.0.0.1:8080/health/ready}"
USER_NAME="${SUDO_USER:-root}"
S3_NAMES=(CYEX_TV_S3_ENDPOINT CYEX_TV_S3_BUCKET CYEX_TV_S3_ACCESS_KEY_ID CYEX_TV_S3_SECRET_ACCESS_KEY CYEX_TV_S3_REGION)

step() { printf '\n== %s\n' "$1"; }
die() { echo "finish-setup: $1" >&2; exit 1; }
problems=()
problem() { echo "PROBLEM  $1"; problems+=("$1"); }

[ "$(id -u)" = 0 ] || die "run it with sudo"
command -v docker > /dev/null || die "Docker isn't installed"
[ -f "$ENV_DIR/api.env" ] && [ -f "$ENV_DIR/worker.env" ] || die "no api.env and worker.env in $ENV_DIR"

# The last assignment of a name, as written (docker reads the last one too).
raw() { sed -n "s/^[[:space:]]*$2=//p" "$ENV_DIR/$1" 2> /dev/null | tail -n 1 || true; }
unquoted() { raw "$@" | tr -d "\"'"; }

# The folder of the pictures; CYEXTV_CDN_DATA is its older name.
CDN_DATA="${CDN_DATA_DIR:-$(unquoted compose.env CDN_DATA_DIR)}"
CDN_DATA="${CDN_DATA:-${CYEXTV_CDN_DATA:-$(unquoted backup.env CYEXTV_CDN_DATA)}}"
CDN_DATA="${CDN_DATA:-/srv/cyex-tv/cdn/data}"

# set_value FILE NAME VALUE: replaces the name's lines, keeps the rest.
set_value() {
    local file="$ENV_DIR/$1" tmp
    [ -e "$file" ] || install -m 640 -o root -g docker /dev/null "$file"
    tmp=$(mktemp)
    grep -vE "^[[:space:]]*$2=" "$file" > "$tmp" || true
    # A last line without a newline would swallow the new one.
    [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ] && echo >> "$tmp"
    printf '%s=%q\n' "$2" "$3" >> "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

# own_backup: the owner's own backup runs elsewhere (check.env), and this repo's isn't set up.
own_backup() {
    local v
    v=$(unquoted check.env CYEXTV_BACKUP_ELSEWHERE)
    case "${v%%[[:space:]#]*}" in yes | true | 1) ;; *) return 1 ;; esac
    [ -z "$(unquoted backup.env CYEXTV_BACKUP_REMOTE)" ]
}

api_container() {
    docker ps -q --filter label=com.docker.compose.project=cyex-tv \
        --filter label=com.docker.compose.service=api | head -n 1
}
api_has_storage() {
    local id env
    id=$(api_container)
    [ -n "$id" ] || return 1
    # Not piped: grep -q closes the pipe early, which pipefail reads as a failure.
    env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id")
    grep -qE '^CYEX_TV_S3_ENDPOINT=.' <<< "$env"
}
start_api() {
    "$INFRA/scripts/compose.sh" up -d --no-deps --no-build api || return 1
    for _ in $(seq 1 "${CYEXTV_WAIT_TRIES:-45}"); do
        curl -fs -m 3 "$API_READY" > /dev/null && return 0
        sleep 2
    done
    return 1
}

step "Storage settings"
install -d -m 700 "$SAVE_DIR"
saved="$SAVE_DIR/api.env.$(date -u +%Y%m%dT%H%M%SZ)"
install -m 600 "$ENV_DIR/api.env" "$saved"
added=0
for n in "${S3_NAMES[@]}"; do
    [ -z "$(raw api.env "$n")" ] || continue
    v=$(raw worker.env "$n")
    [ -n "$v" ] || { [ "$n" = CYEX_TV_S3_REGION ] || problem "$n is in neither api.env nor worker.env"; continue; }
    [ -z "$(tail -c 1 "$ENV_DIR/api.env")" ] || echo >> "$ENV_DIR/api.env"
    printf '%s=%s\n' "$n" "$v" >> "$ENV_DIR/api.env"
    echo "copied $n to api.env"
    added=1
done
[ "$added" = 1 ] || echo "nothing to copy"

step "Who can read the env files"
chown root:docker "$ENV_DIR"
# The group writes here because `git pull` replaces the examples (env/README.md).
chmod 770 "$ENV_DIR"
for f in "$ENV_DIR"/*.env; do
    chown root:docker "$f"
    chmod 640 "$f"
done
echo "root and the docker group only"

step "The api"
if [ "$added" = 0 ] && api_has_storage; then
    echo "already runs with the storage settings"
elif start_api; then
    echo "restarted, and it answers"
else
    echo "the api didn't come up; putting the old api.env back" >&2
    cat "$saved" > "$ENV_DIR/api.env"
    start_api || die "the api doesn't answer with the old settings either: docker logs --tail 50 cyex-tv-api-1"
    die "the api runs as before, without the storage settings: docker logs --tail 50 cyex-tv-api-1"
fi

# The keyboard, also when the output is piped; without one every question is skipped.
{ exec 3< "${CYEXTV_TTY:-/dev/tty}"; } 2> /dev/null || exec 3< /dev/null
ask() { local v; read -r -p "$1: " v <&3 || v=""; printf '%s' "$v" | tr -d '[:space:]'; }
ask_hidden() { local v; read -r -s -p "$1: " v <&3 || v=""; echo >&2; printf '%s' "$v" | tr -d '[:space:]'; }

step "Alerts"
if [ -n "$(raw check.env CYEXTV_ALERT_WEBHOOK)" ]; then
    echo "a webhook is set"
else
    echo "Discord: channel settings, Integrations, Webhooks, New webhook, Copy webhook URL."
    hook=$(ask_hidden "Paste the webhook URL (hidden, Enter skips)")
    if [ -z "$hook" ]; then
        problem "no alert webhook: alerts only go to a log"
    elif [[ "$hook" =~ ^https://(discord|discordapp)\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]]; then
        if curl -fsS -m 10 -H 'Content-Type: application/json' \
            -d '{"content":"cyex.tv: alerts are set up. You get a message here when something fails."}' "$hook" > /dev/null; then
            set_value check.env CYEXTV_ALERT_WEBHOOK "$hook"
            echo "saved; a test message was sent"
        else
            problem "Discord refused the webhook; nothing was saved"
        fi
    else
        problem "that isn't a Discord webhook URL; nothing was saved"
    fi
fi

step "Off-host backups"
if [ -n "$(raw backup.env CYEXTV_BACKUP_REMOTE)" ]; then
    echo "a remote is set"
elif own_backup; then
    echo "your own backup runs elsewhere (to set one up here, delete CYEXTV_BACKUP_ELSEWHERE from check.env)"
else
    echo "A private R2 bucket only for backups, with its own token (Object Read & Write, that bucket only)."
    endpoint=$(ask "S3 endpoint, https://<account id>.r2.cloudflarestorage.com (Enter skips)")
    endpoint="${endpoint%/}"
    if [ -z "$endpoint" ]; then
        own=$(ask "Does a backup of your own copy the database and the pictures off this server? (yes, or Enter for no)")
        if [ "${own,,}" = yes ]; then
            set_value check.env CYEXTV_BACKUP_ELSEWHERE yes
            echo "saved: this repo's backup is no longer expected here"
        else
            problem "no place for off-host backups: they stay on this server"
        fi
    elif ! [[ "$endpoint" =~ ^https://[0-9a-f]{32}(\.eu)?\.r2\.cloudflarestorage\.com$ ]]; then
        problem "that isn't an R2 endpoint (without the bucket name at the end); nothing was saved"
    else
        bucket=$(ask "Bucket name")
        key=$(ask_hidden "Access Key ID (hidden)")
        secret=$(ask_hidden "Secret Access Key (hidden)")
        command -v rclone > /dev/null || { apt-get update -qq && apt-get install -y -qq rclone > /dev/null; } || true
        export RCLONE_CONFIG_CYEXTVBACKUP_TYPE=s3 RCLONE_CONFIG_CYEXTVBACKUP_PROVIDER=Cloudflare \
            RCLONE_CONFIG_CYEXTVBACKUP_REGION=auto RCLONE_CONFIG_CYEXTVBACKUP_NO_CHECK_BUCKET=true \
            RCLONE_CONFIG_CYEXTVBACKUP_ENDPOINT="$endpoint" \
            RCLONE_CONFIG_CYEXTVBACKUP_ACCESS_KEY_ID="$key" RCLONE_CONFIG_CYEXTVBACKUP_SECRET_ACCESS_KEY="$secret"
        if ! command -v rclone > /dev/null; then
            problem "rclone couldn't be installed; nothing was saved"
        elif [ -n "$bucket" ] && echo ok | rclone rcat "cyextvbackup:$bucket/setup-test.txt" 2> /dev/null \
            && rclone deletefile "cyextvbackup:$bucket/setup-test.txt" 2> /dev/null; then
            for n in TYPE PROVIDER REGION NO_CHECK_BUCKET ENDPOINT ACCESS_KEY_ID SECRET_ACCESS_KEY; do
                full="RCLONE_CONFIG_CYEXTVBACKUP_$n"
                set_value backup.env "$full" "${!full}"
            done
            set_value backup.env CYEXTV_BACKUP_REMOTE "cyextvbackup:$bucket"
            echo "saved; writing to the bucket works"
        else
            problem "writing to the backup bucket failed (bucket name, keys or token rights); nothing was saved"
        fi
    fi
fi

step "Backup keys"
SCREEN="${CYEXTV_SCREEN:-/dev/tty}"
# install_tool COMMAND PACKAGE
install_tool() {
    command -v "$1" > /dev/null || { apt-get update -qq && apt-get install -y -qq "$2" > /dev/null; } || true
    command -v "$1" > /dev/null
}
# kept SECRET WHAT: shows it and asks for its end, so a key nobody has kept is never put to use.
kept() {
    printf '\n%s\n\n    %s\n\n' "$2" "$1" >> "$SCREEN"
    [ "$(ask "Put it into your password manager, then type its last 6 characters")" = "${1: -6}" ]
}
remote=$(unquoted backup.env CYEXTV_BACKUP_REMOTE)
if [ -z "$remote" ]; then
    echo "nothing leaves this server, so none are needed"
elif ! { : >> "$SCREEN"; } 2> /dev/null; then
    problem "the backup keys can only be made in a terminal: run this again in one"
else
    if [ -n "$(raw backup.env CYEXTV_BACKUP_AGE_RECIPIENT)" ]; then
        echo "the dumps have theirs"
    elif ! install_tool age-keygen age; then
        problem "age couldn't be installed: no dump leaves this server"
    else
        secret=""
        public=$(ask "Your age public key (age1...), or Enter to make a new pair")
        if [ -z "$public" ]; then
            pair=$(age-keygen 2> /dev/null) || pair=""
            public=$(sed -n 's/^# public key: //p' <<< "$pair")
            secret=$(sed -n '/^AGE-SECRET-KEY-/p' <<< "$pair")
        fi
        if ! [[ "$public" =~ ^age1[0-9a-z]+$ ]]; then
            problem "that isn't an age public key: nothing was saved, and no dump leaves this server"
        elif [ -n "$secret" ] && ! kept "$secret" "The key that opens the off-host database dumps. It isn't stored on this server:"; then
            problem "that isn't the end of the key: nothing was saved, and no dump leaves this server"
        else
            set_value backup.env CYEXTV_BACKUP_AGE_RECIPIENT "$public"
            echo "saved: the dumps are encrypted before they leave this server"
        fi
    fi

    if [ -n "$(raw backup.env CYEXTV_BACKUP_CRYPT_REMOTE)" ]; then
        echo "the pictures have theirs"
    elif ! install_tool rclone rclone; then
        problem "rclone couldn't be installed: the pictures aren't copied"
    else
        # What an earlier server copied opens only with its own password.
        old=$(ask_hidden "The password of pictures an earlier server copied (hidden), or Enter to make a new one")
        secret=${old:-$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')}
        obscured=$(rclone obscure - <<< "$secret") || obscured=""
        # An rclone too old to read the password from here would obscure the hyphen instead.
        if [ "$(rclone reveal "$obscured" 2> /dev/null)" != "$secret" ]; then
            problem "this rclone is too old to set up the encrypted copy: the pictures aren't copied"
        elif [ -z "$old" ] && ! kept "$secret" "The password of the off-host pictures. This server keeps it too, but if you lose the server you need your own copy:"; then
            problem "that isn't the end of the password: nothing was saved, and the pictures aren't copied"
        else
            set_value backup.env RCLONE_CONFIG_CYEXTVCRYPT_TYPE crypt
            set_value backup.env RCLONE_CONFIG_CYEXTVCRYPT_REMOTE "${remote%/}/pictures"
            set_value backup.env RCLONE_CONFIG_CYEXTVCRYPT_PASSWORD "$obscured"
            set_value backup.env CYEXTV_BACKUP_CRYPT_REMOTE cyextvcrypt:
            echo "saved: the pictures are encrypted before they leave this server"
        fi
    fi
    unset secret pair obscured old
    echo "docs/backups.md: how to read these copies, and one step in Cloudflare that keeps the dumps from being deleted"
fi

step "Schedule"
# The jobs use docker, and read every uploaded file: root's crontab where the user can't.
cron_user="$USER_NAME"
if [ "$cron_user" != root ]; then
    id -nG "$cron_user" | grep -qw docker || cron_user=root
    [ ! -d "$CDN_DATA" ] || [ -z "$(sudo -u "$cron_user" find "$CDN_DATA" ! -readable -print -quit 2>&1)" ] || cron_user=root
fi
install -d -o "$cron_user" "$BACKUP_DIR" "$STATE_DIR"
touch "$LOG_DIR/cyextv-backup.log" "$LOG_DIR/cyextv-check.log"
chown "$cron_user" "$LOG_DIR/cyextv-backup.log" "$LOG_DIR/cyextv-check.log"
add=""
if [ "$cron_user" != "$USER_NAME" ]; then
    # The folders above are root's now: a job left in the user's crontab would fail from tonight on.
    theirs=$(crontab -u "$USER_NAME" -l 2> /dev/null || true)
    roots=$(crontab -u root -l 2> /dev/null || true)
    jobs='/(backups/backup|monitoring/check)\.sh'
    if grep -qE "$jobs" <<< "$theirs"; then
        # As they were written, unless root has them already.
        grep -qE "$jobs" <<< "$roots" || add=$(grep -E "$jobs" <<< "$theirs")$'\n'
        { grep -vE "$jobs" <<< "$theirs" || true; } | crontab -u "$USER_NAME" -
        echo "taken out of $USER_NAME's crontab: they need root to read every picture"
    fi
fi
current=$({ crontab -u root -l; [ "$USER_NAME" = root ] || crontab -u "$USER_NAME" -l; } 2> /dev/null || true)
mine=$(crontab -u "$cron_user" -l 2> /dev/null || true)
own_backup || grep -q 'backups/backup.sh' <<< "$current$add" \
    || add+="30 3 * * * CYEXTV_ENV_DIR=$ENV_DIR $INFRA/backups/backup.sh >> $LOG_DIR/cyextv-backup.log 2>&1"$'\n'
grep -q 'monitoring/check.sh' <<< "$current$add" \
    || add+="*/5 * * * * CYEXTV_ENV_DIR=$ENV_DIR $INFRA/monitoring/check.sh >> $LOG_DIR/cyextv-check.log 2>&1"$'\n'
if [ -n "$add" ]; then
    printf '%s\n%s' "$mine" "$add" | sed '/^$/d' | crontab -u "$cron_user" -
    if own_backup; then
        echo "added to $cron_user's crontab: checks every 5 minutes"
    else
        echo "added to $cron_user's crontab: backup at 03:30, checks every 5 minutes"
    fi
else
    echo "already scheduled"
fi
if own_backup && grep -q 'backups/backup.sh' <<< "$current"; then
    echo "the nightly backup was scheduled before and goes on making dumps on this server; it does no harm next to yours"
fi

as_cron() { if [ "$cron_user" = root ]; then "$@"; else sudo -u "$cron_user" CYEXTV_ENV_DIR="$ENV_DIR" CYEXTV_BACKUP_DIR="$BACKUP_DIR" "$@"; fi; }
if own_backup; then
    step "Backup"
    echo "yours runs elsewhere, so none is made or restored here"
else
    step "A backup now, and a test restore (the first copy of the pictures takes a while)"
    as_cron "$INFRA/backups/backup.sh" 2>&1 | tee -a "$LOG_DIR/cyextv-backup.log" \
        || problem "the backup isn't complete: see above"
    # Found by name: they carry the time.
    dump=$(find "$BACKUP_DIR" -name 'cyextv-*.dump' | sort | tail -n 1)
    if [ -n "$dump" ]; then
        as_cron "$INFRA/backups/restore-test.sh" "$dump" || problem "the test restore failed"
    else
        problem "there is no dump to restore"
    fi
fi
as_cron "$INFRA/monitoring/check.sh" >> "$LOG_DIR/cyextv-check.log" 2>&1 || true

"$INFRA/scripts/prelaunch.sh" || true

step "This run"
! own_backup || echo "the launch check can't see a backup of your own, so \"Backups\" has one WARN line: expected"
if [ "${#problems[@]}" = 0 ]; then
    echo "everything it set out to do worked"
else
    printf 'still open: %s\n' "${problems[@]}"
fi
