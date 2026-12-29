#!/usr/bin/env bash
# docker compose with what belongs to this server: the env files, the settings in compose.env, and
# the parts that are set up here (the CDN with s3.env, offline screens with media-worker.env).
# Takes what docker compose takes, as a user in the docker group:
#   scripts/compose.sh ps
#   scripts/compose.sh up -d tv-cdn
#   scripts/compose.sh logs --since 30m api
# Run compose through this: by hand it is easy to forget compose.env, and a CDN whose pictures are in
# another folder then starts on the default one.
set -euo pipefail

INFRA="$(cd "$(dirname "$0")/.." && pwd)"
ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
export CYEXTV_ENV_DIR="$ENV_DIR"
export PLATFORM_DIR="${PLATFORM_DIR:-$(dirname "$INFRA")/platform}"

args=(-f "$INFRA/compose/docker-compose.yaml")
# Where direct uploads are set up, tv-cdn passes them on to tv-s3 and has to reach it.
if grep -qsE '^[[:space:]]*CYEX_TV_S3_UPLOAD_ENDPOINT=.' "$ENV_DIR/api.env"; then
    args+=(-f "$INFRA/compose/direct-uploads.yaml")
fi
if [ -f "$ENV_DIR/compose.env" ]; then args+=(--env-file "$ENV_DIR/compose.env"); fi
if [ -f "$ENV_DIR/s3.env" ]; then args+=(--profile cdn); fi
if [ -f "$ENV_DIR/media-worker.env" ]; then args+=(--profile media); fi

# The bucket's name is set in cdn.env, which only the containers read. The compose file needs it as
# well, for the folders tv-cdn gets.
bucket=$(sed -n 's/^[[:space:]]*CDN_BUCKET=//p' "$ENV_DIR/cdn.env" 2> /dev/null | tail -n 1 | tr -d "\"'") || bucket=""
if [ -n "$bucket" ]; then export CDN_BUCKET="$bucket"; fi

exec docker compose "${args[@]}" "$@"
