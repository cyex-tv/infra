#!/usr/bin/env bash
# First install of cyex.tv on the host. Run with sudo from the infra checkout:
#   sudo scripts/install.sh [source dir]
# Safe to run again when it stopped half way. Once there is an api container it changes nothing and
# points to scripts/deploy.sh, which updates with a dump, a way back and checks.
# The env files live in $CYEXTV_ENV_DIR (default /srv/cyex-tv/infra/env, inside this checkout and
# gitignored): db.env, api.env, events.env, worker.env, s3.env, and optionally media-worker.env,
# cdn.env, check.env, backup.env.
# Without a source dir it uses the files already there. With one (and it isn't the same folder)
# it copies the files in first. It:
#   1. checks the tools (docker with compose, git, curl);
#   2. clones or updates cyex-tv/platform next to this repo (/srv/cyex-tv/platform);
#   3. sets the env dir to root:docker 770 and the files to 640, checks that no env file is
#      tracked by git or world-readable, and runs the preflight;
#   4. builds and starts the stack, and waits until api, events and web answer;
#   5. installs the nightly backup and the 5-minute check in the invoking user's crontab, unless they
#      are scheduled already; no backup where yours runs elsewhere (CYEXTV_BACKUP_ELSEWHERE).
# Nothing here touches cyex-api's containers, network, env or tunnel rules.
set -euo pipefail

INFRA="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(dirname "$INFRA")"
PLATFORM="${PLATFORM_DIR:-$ROOT/platform}"
SRC="${1:-}"
ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
export CYEXTV_ENV_DIR="$ENV_DIR"
USER_NAME="${SUDO_USER:-$USER}"

step() { printf '\n== %s\n' "$1"; }
die() { echo "install: $1" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run it with sudo"

step "Tools"
command -v docker > /dev/null || die "Docker isn't installed (https://docs.docker.com/engine/install/)"
docker compose version > /dev/null 2>&1 || die "the Docker compose plugin is missing"
command -v git > /dev/null || die "git is missing (apt install git)"
command -v curl > /dev/null || die "curl is missing (apt install curl)"
command -v jq > /dev/null || echo "note: jq is missing; the optional R2 usage check needs it (apt install jq)"
command -v rclone > /dev/null || echo "note: rclone is missing; backups stay on this host until it's set up (docs/restores.md)"
id -nG "$USER_NAME" | grep -qw docker || echo "note: $USER_NAME isn't in the docker group; cron jobs need it (usermod -aG docker $USER_NAME)"
echo "ok"

# Stopped ones count too: their database is there, and an update needs what deploy.sh does first.
api=$(docker ps -aq --filter label=com.docker.compose.project=cyex-tv \
    --filter label=com.docker.compose.service=api) || die "Docker doesn't answer (see above); nothing was changed"
[ -z "$api" ] || die "cyex.tv is installed here already; nothing was changed. To update it, as a user in the docker group: scripts/deploy.sh
If the first install stopped before the api ever worked: put right what it named, run scripts/deploy.sh --no-dump (there is nothing to dump yet), then sudo scripts/finish-setup.sh, which schedules the backup and the checks"

step "Platform checkout ($PLATFORM)"
if [ -d "$PLATFORM/.git" ]; then
    sudo -u "$USER_NAME" git -C "$PLATFORM" pull --ff-only
else
    sudo -u "$USER_NAME" git clone https://github.com/cyex-tv/platform "$PLATFORM"
fi
git -C "$PLATFORM" log -1 --format='%h %s'

step "Env files ($ENV_DIR)"
mkdir -p "$ENV_DIR"
if [ -n "$SRC" ]; then
    [ -d "$SRC" ] || die "$SRC isn't a folder"
    if [ "$(cd "$SRC" && pwd)" != "$(cd "$ENV_DIR" && pwd)" ]; then
        for f in db.env api.env events.env worker.env media-worker.env s3.env cdn.env check.env backup.env compose.env; do
            [ -f "$SRC/$f" ] && install -m 640 -o root -g docker "$SRC/$f" "$ENV_DIR/$f" && echo "installed $f"
        done
    fi
else
    echo "using the files already in $ENV_DIR"
fi
chown root:docker "$ENV_DIR"
# The group writes here because `git pull` replaces the examples (env/README.md).
chmod 770 "$ENV_DIR"
for f in "$ENV_DIR"/*.env; do
    [ -e "$f" ] || continue
    chown root:docker "$f"
    chmod 640 "$f"
done
# The real files sit inside a git checkout: nothing in env/ may be tracked except the examples.
"$INFRA/scripts/preflight.sh" --git-only || die "env files are tracked by git; see above"
for f in "$ENV_DIR"/*.env; do
    [ -e "$f" ] || continue
    perms=$(stat -c '%a' "$f")
    [ "${perms: -1}" = 0 ] || die "$(basename "$f") is world-readable ($perms); refusing to run"
done
"$INFRA/scripts/preflight.sh" "$ENV_DIR" || die "the preflight failed; fix the env files and run this again"

step "Build and start (the first build takes a while)"
export PLATFORM_DIR="$PLATFORM"
"$INFRA/scripts/compose.sh" build --pull
# Where the services have a database role of their own, it has to be there before they start.
"$INFRA/scripts/compose.sh" up -d --no-build tv-db
"$INFRA/db/app-role.sh" || die "the services' database role isn't ready (docs/database-role.md)"
"$INFRA/scripts/compose.sh" up -d --no-build

step "Waiting for the services"
wait_for() {
    local name=$1 url=$2
    for _ in $(seq 1 60); do
        curl -fs -m 3 "$url" > /dev/null && { echo "$name answers"; return 0; }
        sleep 2
    done
    echo "$name doesn't answer at $url; logs: scripts/compose.sh logs --tail 50 $name" >&2
    return 1
}
ok=1
wait_for api http://127.0.0.1:8080/health/ready || ok=0
wait_for events http://127.0.0.1:8081/health || ok=0
wait_for web http://127.0.0.1:8082/developers || ok=0
[ "$ok" = 1 ] || die "a service didn't start"

step "Cron: the nightly backup and the 5-minute check"
mkdir -p /var/backups/cyextv /var/lib/cyextv-check
chown "$USER_NAME" /var/backups/cyextv /var/lib/cyextv-check
touch /var/log/cyextv-backup.log /var/log/cyextv-check.log
chown "$USER_NAME" /var/log/cyextv-backup.log /var/log/cyextv-check.log
mine=$(sudo -u "$USER_NAME" crontab -l 2>/dev/null || true)
# finish-setup.sh may have moved them to root's.
current="$mine"$'\n'$(crontab -u root -l 2>/dev/null || true)
unquoted() { sed -n "s/^[[:space:]]*$2=//p" "$ENV_DIR/$1" 2> /dev/null | tail -n 1 | tr -d "\"'" || true; }
# own_backup: as in finish-setup.sh.
own_backup() {
    local v
    v=$(unquoted check.env CYEXTV_BACKUP_ELSEWHERE)
    case "${v%%[[:space:]#]*}" in yes | true | 1) ;; *) return 1 ;; esac
    [ -z "$(unquoted backup.env CYEXTV_BACKUP_REMOTE)" ]
}
add=""
if own_backup; then
    echo "your own backup runs elsewhere (check.env), so this repo's isn't scheduled"
elif ! grep -q 'backups/backup.sh' <<< "$current"; then
    add+="30 3 * * * CYEXTV_ENV_DIR=$ENV_DIR $INFRA/backups/backup.sh >> /var/log/cyextv-backup.log 2>&1"$'\n'
fi
grep -q 'monitoring/check.sh' <<< "$current" \
    || add+="*/5 * * * * CYEXTV_ENV_DIR=$ENV_DIR $INFRA/monitoring/check.sh >> /var/log/cyextv-check.log 2>&1"$'\n'
if [ -n "$add" ]; then
    printf '%s\n%s' "$mine" "$add" | sed '/^$/d' | sudo -u "$USER_NAME" crontab -
    echo "added to $USER_NAME's crontab"
else
    echo "already there"
fi

step "Done"
cat <<MSG
The stack runs on 127.0.0.1:8080 (api), 8081 (events) and 8082 (web).
Next:
  1. Tunnel hostnames: docs/tunnel.md (api.cyex.tv, cyex.tv, the www redirect).
  2. From anywhere: scripts/smoke.sh
  3. The first manual test: docs/first-sweep.md
MSG
