#!/usr/bin/env bash
# The role cyextv_app, which the services connect as instead of the Postgres superuser
# (docs/database-role.md): makes it where it is missing, gives it the password the env files have for it
# (CYEX_TV_DATABASE_URL), hands it the database with everything in it (db/app-role.sql), and tries it.
# As a user in the docker group, with tv-db running:
#   db/app-role.sh
# Services that connect as it can't start before this has run on a new or a restored database.
# scripts/install.sh does it on a new server; after a restore you do. Safe to run again, and without the
# role in any env file it does nothing.
set -euo pipefail

INFRA="$(cd "$(dirname "$0")/.." && pwd)"
ENV_DIR="${CYEXTV_ENV_DIR:-/srv/cyex-tv/infra/env}"
die() { echo "app-role: $1" >&2; exit 1; }

found=""
for f in api events worker media-worker; do
    [ -e "$ENV_DIR/$f.env" ] || continue
    found+=$(sed -nE 's#^[[:space:]]*CYEX_TV_DATABASE_URL=["'\'']?postgres://cyextv_app:([^@]*)@.*#\1#p' "$ENV_DIR/$f.env" | tail -n 1)$'\n'
done
password=$(sed '/^$/d' <<< "$found" | sort -u)
if [ -z "$password" ]; then
    echo "no env file has a URL with cyextv_app: nothing to do"
    exit 0
fi
[[ "$password" != *$'\n'* ]] || die "the env files have different passwords for cyextv_app"
[[ "$password" =~ ^[A-Za-z0-9]+$ ]] || die "the password of cyextv_app has to be letters and digits (openssl rand -hex 32)"

# Over TCP: while a new Postgres sets itself up, it answers on its socket only.
ready=0
for _ in $(seq 1 60); do
    if docker exec cyextv-db pg_isready -q -h 127.0.0.1 2> /dev/null; then
        ready=1
        break
    fi
    sleep 1
done
[ "$ready" = 1 ] || die "tv-db doesn't answer (scripts/compose.sh up -d tv-db)"

# The password goes in on stdin, here and below: a command line is readable for everyone on the server.
{
    cat "$INFRA/db/app-role.sql"
    printf "ALTER ROLE cyextv_app PASSWORD '%s';\n" "$password"
} | docker exec -i cyextv-db sh -c 'psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'

# By its name: from 127.0.0.1 Postgres asks for no password.
docker exec -i cyextv-db sh -c 'read -r PGPASSWORD; export PGPASSWORD
    psql -X -h tv-db -U cyextv_app -d "$POSTGRES_DB" -tAc "SELECT 1"' <<< "$password" > /dev/null \
    || die "cyextv_app can't sign in"
echo "cyextv_app has the tables, and signs in with the password in the env files"
