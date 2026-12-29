#!/usr/bin/env bash
# The nightly backup (docs/backups.md): a dump of tv-db, kept on this host for 14 days and copied off
# it, and an off-host copy of the pictures.
#
# Run from cron as a user in the docker group, e.g. at 03:30 every night:
#   30 3 * * * /srv/cyex-tv/infra/backups/backup.sh >> /var/log/cyextv-backup.log 2>&1
# With --fewer-pictures it copies the pictures even when over half of them are gone.
# With --dump-only it makes the dump on this host and nothing else: scripts/deploy.sh does that before
# a deploy that can't be taken back. No backup.env is needed, and it doesn't count as the nightly backup.
#
# Every step runs, whatever became of the one before, and the run ends with an error when one of them
# failed. Only a run in which all of them worked writes its time into /var/lib/cyextv-check/backup-ok,
# last of all: monitoring/check.sh alerts when that is over 26 hours old.
#
# Nothing leaves this host unencrypted. The dump goes as `.dump.age`, encrypted to the age public key
# in CYEXTV_BACKUP_AGE_RECIPIENT; the private key is never here. The pictures, private originals
# included, go through CYEXTV_BACKUP_CRYPT_REMOTE, an rclone `crypt` remote. What has no key yet isn't
# copied, and that is a failed step. scripts/finish-setup.sh makes both.
#
# Settings are read from the environment, and from ${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}/backup.env if that file exists
# (see env/backup.env.example); the file wins.
set -uo pipefail
umask 077

fewer=0
dump_only=0
case "${1:-}" in
    '') ;;
    --fewer-pictures) fewer=1 ;;
    --dump-only) dump_only=1 ;;
    *) echo "backup: unknown option $1 (--fewer-pictures or --dump-only)" >&2; exit 2 ;;
esac

failed=0
say() { echo "$(date -u +%FT%TZ) $1"; }
fail() {
    say "ERROR: $1" >&2
    failed=1
}

ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
ENV_FILE="${CYEXTV_BACKUP_ENV:-$ENV_DIR/backup.env}"
if [ -e "$ENV_FILE" ]; then
    # Bash goes on after a line it can't use (`NAME= value`), and would write the value into the log.
    bash -euc '. "$1"' _ "$ENV_FILE" > /dev/null 2>&1 \
        || fail "$(id -un) can't read $ENV_FILE, or a line in it isn't NAME=value (no space after the =, quotes around a value with spaces)"
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE" 2> /dev/null
    set +a
fi

# value FILE NAME: the last assignment of NAME in an env file, quotes stripped.
value() { sed -n "s/^[[:space:]]*$2=//p" "$ENV_DIR/$1" 2> /dev/null | tail -n 1 | tr -d "\"'"; }

DIR="${CYEXTV_BACKUP_DIR:-/var/backups/cyextv}"
KEEP_DAYS="${CYEXTV_BACKUP_KEEP_DAYS:-14}"
REMOTE="${CYEXTV_BACKUP_REMOTE:-}"
AGE_RECIPIENT="${CYEXTV_BACKUP_AGE_RECIPIENT:-}"
CRYPT="${CYEXTV_BACKUP_CRYPT_REMOTE:-}"
# CYEXTV_CDN_DATA is this folder's older name.
CDN_DATA="${CDN_DATA_DIR:-$(value compose.env CDN_DATA_DIR)}"
CDN_DATA="${CDN_DATA:-${CYEXTV_CDN_DATA:-/srv/cyex-tv/cdn/data}}"
STATE="${CYEXTV_CHECK_STATE:-$(value check.env CYEXTV_CHECK_STATE)}"
STATE="${STATE:-/var/lib/cyextv-check}"
STAMP="$(date -u +%Y-%m-%dT%H%M%SZ)"
FILE="$DIR/cyextv-$STAMP.dump"

if ! { mkdir -p "$DIR" && chmod 700 "$DIR"; }; then fail "can't write to $DIR"; fi
# Half a dump is none: this run's goes in any case, and those of runs that were cut off.
trap 'rm -f "$FILE.partial" "$FILE.age.partial"' EXIT
find "$DIR" -maxdepth 1 -name 'cyextv-*.partial' -mmin +720 -delete

# Custom format: compressed, and pg_restore can pick tables from it. Unlogged tables stay out: they hold
# the visitor count's secret and marks of the day.
dump() {
    docker exec cyextv-db \
        sh -c 'pg_dump --format=custom --no-owner --no-unlogged-table-data -U "$POSTGRES_USER" "$POSTGRES_DB"' \
        > "$FILE.partial"
}

# has_room: whether the dump fits for certain. It is packed and has no indexes, so it is smaller than the
# database; the gigabyte on top is for tv-db, which stops on a full disk.
has_room() {
    local size free
    size=$(docker exec cyextv-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT pg_database_size(current_database())"')
    if ! [[ "$size" =~ ^[0-9]+$ ]]; then
        fail "tv-db doesn't answer"
        return 1
    fi
    free=$(df --output=avail -B1 "$DIR" 2> /dev/null | tail -n 1 | tr -dc '0-9')
    [ "${free:-0}" -lt $(( size + 1000000000 )) ] || return 0
    fail "$DIR has $(( ${free:-0} / 1000000 )) MB free, and a dump needs up to $(( size / 1000000 + 1000 )) MB to be safe (docker builder prune frees the most)"
    return 1
}

# has_accounts: the dump can be read, and at least one account (a line that starts with its UUID) is in it.
# Any other is no backup: kept, an emptied database's would be the newest and the good ones would go.
has_accounts() {
    docker exec -i cyextv-db pg_restore --data-only --table=accounts --file=- < "$FILE.partial" \
        | grep -c '^[0-9a-f]\{8\}-' > /dev/null
}

upload() {
    age -r "$AGE_RECIPIENT" -o "$FILE.age.partial" "$FILE" \
        && mv "$FILE.age.partial" "$FILE.age" \
        && rclone copy --immutable "$FILE.age" "$REMOTE/"
}

# Old dumps go, here and off-host: the privacy policy says erased data leaves the backups after 14
# days. The newest one stays whatever its age, so failing nights never delete the last backup.
prune_here() {
    local newest dumps=(-maxdepth 1 \( -name 'cyextv-*.dump' -o -name 'cyextv-*.dump.age' \))
    newest=$(find "$DIR" "${dumps[@]}" | sort | tail -n 1)
    newest=$(basename "${newest:-none}" .age)
    find "$DIR" "${dumps[@]}" -mmin +"$((KEEP_DAYS * 1440))" ! -name "$newest" ! -name "$newest.age" -delete
}
prune_remote() {
    local newest
    newest=$(rclone lsf --files-only --include '/cyextv-*' "$REMOTE" | sort | tail -n 1) || return 1
    [ -n "$newest" ] || return 0
    rclone delete --max-depth 1 --min-age "${KEEP_DAYS}d" \
        --filter "- /$newest" --filter '+ /cyextv-*' --filter '- *' "$REMOTE"
}

# in_crypt PATH: a path in the crypt remote, which may be `name:` or `name:folder`.
in_crypt() {
    case "$CRYPT" in
        *:) echo "$CRYPT$1" ;;
        *) echo "${CRYPT%/}/$1" ;;
    esac
}

# most_are_here: whether at least half of the pictures in the copy are still on this host, else `why` says
# what is wrong. No clean-up takes half in a night; a disk that isn't mounted does.
most_are_here() {
    local here there code=0
    there=$(rclone lsf -R --files-only "$(in_crypt now)" | wc -l) || code=$?
    # 3: no such folder, so this is the first copy.
    [ "$code" != 3 ] || return 0
    here=$(find "$CDN_DATA" -type f | wc -l)
    if [ "$code" != 0 ]; then
        why="the copy on $CRYPT can't be read"
    elif [ "$((here * 2))" -lt "$((there))" ]; then
        why="only $((here)) of the $((there)) in the copy are still here. If they were meant to go: $0 --fewer-pictures"
    else
        return 0
    fi
    return 1
}

# `now` is the folder as it is tonight. A picture that is gone or changed since last night moves to
# `gone/<time>`. Not while tv-s3 is stopped: somebody may be putting the pictures back, and what isn't here
# yet would leave the copy they come from.
copy_pictures() {
    local id used="" why=""
    id=$(docker ps -q --filter label=com.docker.compose.project=cyex-tv \
        --filter label=com.docker.compose.service=tv-s3 | head -n 1)
    if [ -n "$id" ]; then
        used=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$id")
    fi
    if [ -n "$used" ] && [ "${used%/}" != "${CDN_DATA%/}" ] && ! [ "$used" -ef "$CDN_DATA" ]; then
        fail "the pictures aren't copied: tv-s3 keeps them in $used, not in $CDN_DATA (write CDN_DATA_DIR=$used into compose.env)"
    elif [ ! -d "$CDN_DATA" ]; then
        fail "the pictures aren't copied: there is no $CDN_DATA, or $(id -un) can't see it (write CDN_DATA_DIR=<the folder> into compose.env)"
    elif [ -e "$ENV_DIR/s3.env" ] && [ -z "$id" ]; then
        fail "the pictures aren't copied: tv-s3 isn't running"
    elif [ -z "$CRYPT" ]; then
        fail "the pictures aren't copied: CYEXTV_BACKUP_CRYPT_REMOTE isn't set, and they leave this host only encrypted (sudo scripts/finish-setup.sh sets it up)"
    elif ! rclone cryptdecode --reverse "$CRYPT" probe > /dev/null; then
        fail "the pictures aren't copied: CYEXTV_BACKUP_CRYPT_REMOTE ($CRYPT) isn't an rclone crypt remote"
    elif [ "$fewer" = 0 ] && ! most_are_here; then
        fail "the pictures aren't copied: $why"
    elif rclone sync --backup-dir "$(in_crypt "gone/$STAMP")" "$CDN_DATA" "$(in_crypt now)"; then
        say "copied $CDN_DATA to $CRYPT"
    else
        fail "the pictures weren't copied completely"
    fi
}

# By the night they went, not by a picture's own age.
prune_gone() {
    local names name oldest code=0
    oldest=$(date -u -d "-$KEEP_DAYS days" +%Y-%m-%dT%H%M%SZ)
    names=$(rclone lsf --dirs-only "$(in_crypt gone)") || code=$?
    # 3: no such folder, so nothing has gone yet.
    if [ "$code" = 3 ]; then return 0; elif [ "$code" != 0 ]; then return 1; fi
    while read -r name; do
        name=${name%/}
        case "$name" in 20??-??-??T??????Z) ;; *) continue ;; esac
        if [[ "$name" < "$oldest" ]]; then
            rclone purge "$(in_crypt "gone/$name")" < /dev/null || return 1
        fi
    done <<< "$names"
}

if [ "$dump_only" = 1 ] && ! has_room; then
    : # It said why.
elif ! dump; then
    fail "tv-db wasn't dumped"
elif ! has_accounts; then
    fail "tonight's dump isn't kept: it can't be read, or there is no account in it"
elif mv "$FILE.partial" "$FILE"; then
    say "dumped $(du -h "$FILE" | cut -f1) to $FILE"
else
    fail "tonight's dump can't be written to $FILE"
fi
prune_here || fail "old dumps in $DIR weren't removed"
if [ "$dump_only" = 1 ]; then
    [ -f "$FILE" ]
    exit
fi

# no_remote_meant: there is no backup.env, or it says so with nothing after the `=`.
no_remote_meant() {
    [ ! -e "$ENV_FILE" ] || grep -qE "^[[:space:]]*CYEXTV_BACKUP_REMOTE=[\"']*[[:space:]]*(#.*)?\$" "$ENV_FILE"
}

if [ -z "$REMOTE" ] && no_remote_meant; then
    say "WARNING: CYEXTV_BACKUP_REMOTE isn't set; the dump and the pictures are on this host only" >&2
elif [ -z "$REMOTE" ]; then
    fail "the dump and the pictures stay on this host: $ENV_FILE doesn't set CYEXTV_BACKUP_REMOTE (sudo scripts/finish-setup.sh does; if it is meant, write CYEXTV_BACKUP_REMOTE= with nothing after it)"
else
    if [ ! -f "$FILE" ]; then
        :
    elif [ -z "$AGE_RECIPIENT" ]; then
        fail "the dump stays on this host: CYEXTV_BACKUP_AGE_RECIPIENT isn't set, and it leaves only encrypted (sudo scripts/finish-setup.sh sets it up)"
    elif ! command -v age > /dev/null; then
        fail "the dump stays on this host: age isn't installed (sudo apt install age)"
    elif upload; then
        say "copied $(basename "$FILE").age to $REMOTE"
    else
        fail "the dump didn't reach $REMOTE"
    fi
    prune_remote || fail "old dumps on $REMOTE weren't removed"

    # On a server that keeps its pictures on R2 there is no s3.env and no folder.
    if [ -e "$ENV_DIR/s3.env" ] || [ -d "$CDN_DATA" ]; then
        copy_pictures
        if [ -n "$CRYPT" ]; then
            prune_gone || fail "pictures gone for over $KEEP_DAYS days weren't removed from $CRYPT"
        fi
    fi
fi

if [ "$failed" = 0 ]; then
    # Readable for the check, whoever it runs as.
    if date +%s > "$STATE/.backup-ok" && chmod 644 "$STATE/.backup-ok" && mv -f "$STATE/.backup-ok" "$STATE/backup-ok"; then
        say "every step worked"
        exit 0
    fi
    fail "can't write $STATE/backup-ok, which monitoring/check.sh reads (sudo install -d -o $(id -un) $STATE)"
fi
say "this backup is NOT complete: see the errors above" >&2
exit 1
