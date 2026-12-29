#!/usr/bin/env bash
# Updates cyex.tv with as little slowdown as possible. Run from the infra checkout, as a user in
# the docker group:
#   scripts/deploy.sh                   pull both repos, build, swap
#   scripts/deploy.sh --no-pull         build and swap what is checked out
#   scripts/deploy.sh --back            swap back to the images that ran before the last deploy; once
#                                       more returns to the newer ones
#   scripts/deploy.sh --skip-preflight  go on whatever scripts/preflight.sh finds
#   scripts/deploy.sh --no-dump         no dump before a deploy that can't be taken back: only with a
#                                       fresh backup of your own
# It:
#   1. pulls cyex-tv/platform and this repo (fast-forward only), and checks the env files;
#   2. builds the new images, on the newest base images, while the old containers keep serving. The
#      Rust compiler gets CYEXTV_BUILD_JOBS cores (default 2), so the live api, database and website
#      keep the rest, and cached dependencies mean only the changed crates compile (platform
#      Dockerfile);
#   3. names the images that run now <image>:previous, which is what --back swaps to. Where --back
#      couldn't help, because the api from before doesn't start on a database the new one has changed,
#      it dumps the database on this host first (backups/backup.sh --dump-only), and stops without one;
#   4. swaps only the containers whose image or settings changed (a few seconds each), so the
#      slow part, the build, happens while the old ones still serve;
#   5. checks that every service answers, and removes images that have no name any more.
# A build that fails changes nothing: the running containers stay as they were.
# With s3.env present the CDN profile is included, so tv-s3 and tv-cdn stay up to date too;
# with media-worker.env the media profile is (docs/offline-screens.md).
# Nothing here touches cyex-api's containers, network, env or tunnel rules.
set -euo pipefail

INFRA="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(dirname "$INFRA")"
PLATFORM="${PLATFORM_DIR:-$ROOT/platform}"
ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
JOBS="${CYEXTV_BUILD_JOBS:-2}"
API="http://127.0.0.1:8080"
CDN="http://127.0.0.1:8083"

step() { printf '\n== %s (%s)\n' "$1" "$(date +%T)"; }
die() { echo "deploy: $1" >&2; exit 1; }

pull=1
back=0
preflight=1
dump=1
for arg in "$@"; do
    case "$arg" in
        --no-pull) pull=0 ;;
        --back) back=1 ;;
        --skip-preflight) preflight=0 ;;
        --no-dump) dump=0 ;;
        *) die "unknown option $arg (--no-pull, --back, --skip-preflight or --no-dump)" ;;
    esac
done

compose() { PLATFORM_DIR="$PLATFORM" CYEXTV_ENV_DIR="$ENV_DIR" CYEXTV_BUILD_JOBS="$JOBS" "$INFRA/scripts/compose.sh" "$@"; }

docker compose version > /dev/null 2>&1 || die "the Docker compose plugin is missing"

# The services with an image of ours, and that image's name.
BUILT=(api events worker tv-media-worker web tv-cdn)
image_of() { echo "cyex-tv-${1#tv-}"; }

# Every service that should run here.
SERVICES=(api events web worker)
[ ! -f "$ENV_DIR/media-worker.env" ] || SERVICES+=(tv-media-worker)
[ ! -f "$ENV_DIR/s3.env" ] || SERVICES+=(tv-s3 tv-cdn)

container() {
    docker ps -q --filter label=com.docker.compose.project=cyex-tv \
        --filter "label=com.docker.compose.service=$1" | head -n 1
}
code() { curl -s -o /dev/null -m 5 -w '%{http_code}' "$1" || true; }

# The folder of one listed emote's pictures; empty when none is listed or the api doesn't say.
listed_emote() {
    local answer
    answer=$(curl -fs -m 10 -H 'Content-Type: application/json' \
        -d '{"query":"{ searchEmotes(query: \"\", page: 1, perPage: 1) { items { host } } }"}' "$API/v1/gql") || return 0
    sed -nE 's#.*(/emotes/[0-9a-f]{64}).*#\1#p' <<< "$answer"
}

# answers SERVICE: one look, no waiting.
answers() {
    local id metrics folder
    case "$1" in
        api) curl -fs -m 3 -o /dev/null "$API/health/ready" ;;
        events) curl -fs -m 3 -o /dev/null http://127.0.0.1:8081/health ;;
        web) curl -fs -m 3 -o /dev/null http://127.0.0.1:8082/developers ;;
        worker | tv-media-worker)
            # No port on the host, so from inside. The worker also says whether it reaches tv-db.
            id=$(container "$1")
            [ -n "$id" ] || return 1
            metrics=$(docker exec "$id" curl -fs -m 3 http://127.0.0.1:9100/metrics 2> /dev/null) || return 1
            ! grep -q '^cyex_tv_metrics_db_up 0' <<< "$metrics"
            ;;
        # It refuses whoever doesn't sign, so any answer will do.
        tv-s3) [ "$(code http://127.0.0.1:7070/)" != 000 ] ;;
        tv-cdn)
            # A picture that has to be there, or, on a site without emotes, a plain "not found".
            folder=$(listed_emote)
            if [ -n "$folder" ]; then
                [ "$(code "$CDN$folder/1x.webp")" = 200 ]
            else
                [ "$(code "$CDN/emotes/none")" = 404 ]
            fi
            ;;
    esac
}

check() {
    local svc ok=1
    step "Check"
    for svc in "${SERVICES[@]}"; do
        for _ in $(seq 1 "${CYEXTV_WAIT_TRIES:-60}"); do
            if answers "$svc"; then
                echo "$svc answers"
                continue 2
            fi
            sleep 2
        done
        echo "$svc doesn't answer as it should; logs: scripts/compose.sh logs --tail 50 $svc" >&2
        ok=0
    done
    [ "$ok" = 1 ]
}

# Only what works is worth going back to, and only a deploy that changes something may replace it: a
# second try of a broken deploy must not make the broken images the previous ones.
keep_previous() {
    local svc id changed=0
    for svc in "${BUILT[@]}"; do
        id=$(container "$svc")
        [ -n "$id" ] || continue
        [ "$(docker inspect -f '{{.Image}}' "$id")" = "$(docker image inspect -f '{{.Id}}' "$(image_of "$svc"):local")" ] || changed=1
    done
    [ "$changed" = 1 ] || return 0
    for svc in api events web; do
        if ! answers "$svc"; then
            echo "$svc doesn't answer now, so --back stays with the images from before"
            return 0
        fi
    done
    for svc in "${BUILT[@]}"; do
        id=$(container "$svc")
        [ -z "$id" ] || docker tag "$(docker inspect -f '{{.Image}}' "$id")" "$(image_of "$svc"):previous" \
            || echo "the image $svc runs from couldn't be kept" >&2
    done
    echo "the images that run now are kept as :previous"
}

# can_go_back: the api from before has the label that says it starts on a database a later one has migrated
# (platform Dockerfile). One without it doesn't start there.
can_go_back() {
    [ "$(docker image inspect -f '{{index .Config.Labels "tv.cyex.later-database"}}' cyex-tv-api:previous 2> /dev/null)" = ok ]
}

# api_changes: the swap starts another api than the one that runs, and only the api changes the database's
# tables. A second run of the same deploy doesn't, and must not dump what the first one is still changing.
api_changes() {
    local id
    id=$(container api)
    [ -z "$id" ] || [ "$(docker inspect -f '{{.Image}}' "$id")" != "$(docker image inspect -f '{{.Id}}' cyex-tv-api:local)" ]
}

# dump_first: a dump in the nightly backup's folder. Where that belongs to somebody else (the nightly backup
# may run as root), with sudo.
dump_first() {
    local dir as=()
    dir=$(sed -n 's/^[[:space:]]*CYEXTV_BACKUP_DIR=//p' "$ENV_DIR/backup.env" 2> /dev/null | tail -n 1 | tr -d "\"'") || dir=""
    dir="${dir:-${CYEXTV_BACKUP_DIR:-/var/backups/cyextv}}"
    mkdir -p "$dir" 2> /dev/null || true
    if [ "$(id -u)" != 0 ] && [ ! -O "$dir" ]; then
        echo "$dir isn't $(id -un)'s, so this takes sudo, which may ask for your password"
        as=(sudo)
    fi
    "${as[@]}" env CYEXTV_ENV_DIR="$ENV_DIR" CYEXTV_BACKUP_DIR="$dir" "$INFRA/backups/backup.sh" --dump-only
}

# need_database: goes on only with a healthy tv-db. The services wait for it, so without it they don't start.
need_database() {
    local state
    for _ in $(seq 1 30); do
        state=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' cyextv-db 2> /dev/null) || state=""
        [ "$state" = "running starting" ] || break
        sleep 2
    done
    [ "$state" = "running healthy" ] \
        || die "the database (tv-db) isn't healthy, and the other services need it. Its log says why: scripts/compose.sh logs --tail 50 tv-db (docs/deploy.md, \"When the database doesn't start\")"
}

# start: only containers whose image or settings changed are recreated; the rest keep running.
all_started=1
start() {
    compose up -d --no-build && return
    all_started=0
    echo "not every container started" >&2
    need_database
}

# need_all_started: after check. Where compose stopped half way, containers from before may still answer.
need_all_started() {
    [ "$all_started" = 1 ] \
        || die "every service answers, but not every container started (compose says why, under \"$1\" above), so some may still be the ones from before. Put that right, then: scripts/compose.sh up -d --no-build"
}

if [ "$back" = 1 ]; then
    step "Back to the images from before the last deploy"
    if docker image inspect cyex-tv-api:previous > /dev/null 2>&1 && ! can_go_back && answers api; then
        die "nothing was changed: the api works now, and the one from before wouldn't start on this database (docs/deploy.md, \"Rolling back\")"
    fi
    found=0
    for svc in "${BUILT[@]}"; do
        image=$(image_of "$svc")
        docker image inspect "$image:previous" > /dev/null 2>&1 || continue
        newer=$(docker image inspect -f '{{.Id}}' "$image:local" 2> /dev/null || true)
        docker tag "$image:previous" "$image:local"
        [ -z "$newer" ] || docker tag "$newer" "$image:previous"
        echo "$image"
        found=1
    done
    [ "$found" = 1 ] || die "no images from an earlier deploy are kept here"
    start
    check || die "not every service came back. scripts/deploy.sh --back once more returns to the images that ran until now"
    need_all_started "Back to the images from before the last deploy"
    echo "swapped. The next deploy builds what is on main, so fix or revert it there first"
    exit 0
fi

[ -d "$PLATFORM/.git" ] || die "no platform checkout at $PLATFORM (on a new server run scripts/install.sh; otherwise: git clone https://github.com/cyex-tv/platform $PLATFORM)"

if [ "$pull" = 1 ]; then
    step "Pull"
    # git replaces the examples in there, and stops half-way when it can't.
    [ -w "$INFRA/env" ] \
        || die "$(id -un) can't write in $INFRA/env, and git has to: sudo chown root:docker $INFRA/env && sudo chmod 770 $INFRA/env"
    git -C "$INFRA" pull --ff-only
    git -C "$PLATFORM" pull --ff-only
    # The rest is done by the script this pull brought.
    exec "$INFRA/scripts/deploy.sh" --no-pull "$@"
fi
echo "platform $(git -C "$PLATFORM" rev-parse --short HEAD), infra $(git -C "$INFRA" rev-parse --short HEAD)"

if [ "$preflight" = 1 ]; then
    step "Env files"
    "$INFRA/scripts/preflight.sh" "$ENV_DIR" \
        || die "the env files need the changes above; nothing was changed (--skip-preflight goes on without them)"
fi

step "Build (the site keeps running on the old images; $JOBS compiler cores)"
start=$(date +%s)
CYEX_TV_BUILD_SHA="$(git -C "$PLATFORM" rev-parse --short=12 HEAD)" compose build --pull
echo "built in $(( $(date +%s) - start )) s"

step "The way back"
keep_previous
if ! can_go_back && api_changes; then
    echo "--back can't undo this deploy: the api from before doesn't start on a database the new one has changed"
    if [ "$dump" = 1 ]; then
        dump_first \
            || die "stopped before the swap, and the site runs as before: the database couldn't be dumped (see above), and without a backup there is no way back. Put that right and run this again. With a fresh backup of your own: scripts/deploy.sh --no-dump"
        echo "that dump is the way back (docs/deploy.md, \"Rolling back\"). The nightly backup removes it after 14 days; if that doesn't run here, delete it yourself by then"
    else
        echo "no dump is made (--no-dump): the backup of your own is the way back"
    fi
fi

step "Swap"
start

if ! check; then
    need_database
    can_go_back || die "not every service came back, and --back can't help this time: the api from before doesn't start once the new one has changed the database. The logs named above say what to fix; if the api's has no error, it may still be changing the database (docs/deploy.md, \"Rolling back\")"
    die "not every service came back. scripts/deploy.sh --back returns to the images from before"
fi

need_all_started Swap

# The images the swap replaced a deploy ago are untagged now; the build cache (cargo and npm) is kept.
docker image prune -f > /dev/null
echo "deployed in $(( $(date +%s) - start )) s"
