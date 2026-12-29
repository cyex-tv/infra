#!/usr/bin/env bash
# The tested restore (PLAN.md Phase 9): restores a dump into a throwaway Postgres next to
# production, checks it, and removes it with its data. Production is only asked for its migrations.
#
#   backups/restore-test.sh /var/backups/cyextv/cyextv-<stamp>.dump
#
# An encrypted dump (`.dump.age`) needs the age private key file, kept off the production host:
#
#   CYEXTV_RESTORE_AGE_IDENTITY=/path/to/age-key.txt backups/restore-test.sh cyextv-<stamp>.dump.age
#
# Run it monthly and after any schema change; write the date and result in docs/restores.md.
set -euo pipefail

DUMP="${1:?usage: restore-test.sh <dump file>}"
NAME="cyextv-restore-test-$$"

die() { echo "restore test FAILED: $1" >&2; exit 1; }

# The container is a full copy of the database: no network, and its volume goes with it.
cleanup() { docker rm -fv "$NAME" > /dev/null 2>&1 || true; }
trap cleanup EXIT

docker run -d --rm --network none --name "$NAME" -e POSTGRES_PASSWORD=restore-test -e POSTGRES_DB=cyextv \
    postgres:17-alpine > /dev/null
# Over TCP: while it sets itself up, Postgres answers on its socket only and then restarts.
ready=0
for _ in $(seq 1 30); do
    if docker exec "$NAME" pg_isready -h 127.0.0.1 -U postgres -d cyextv > /dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
[ "$ready" = 1 ] || die "the throwaway Postgres didn't start"

case "$DUMP" in
    *.age)
        IDENTITY="${CYEXTV_RESTORE_AGE_IDENTITY:?set CYEXTV_RESTORE_AGE_IDENTITY to the age private key file for an encrypted dump}"
        age -d -i "$IDENTITY" "$DUMP" | docker exec -i "$NAME" pg_restore --no-owner --no-acl -U postgres -d cyextv
        ;;
    *)
        docker exec -i "$NAME" pg_restore --no-owner --no-acl -U postgres -d cyextv < "$DUMP"
        ;;
esac

# The restore counts when the core tables are there, it holds accounts, and it is at the migration
# its database was at when it was dumped.
q() { docker exec "$NAME" psql -U postgres -d cyextv -tAc "$1"; }
for table in accounts identities emote_sets emotes files roles audit_log events_outbox jobs; do
    q "SELECT 1 FROM $table LIMIT 1" > /dev/null
done
accounts=$(q 'SELECT count(*) FROM accounts')
migration=$(q 'SELECT coalesce(max(version), 0) FROM _sqlx_migrations')
echo "accounts:   $accounts"
echo "emotes:     $(q 'SELECT count(*) FROM emotes')"
echo "sets:       $(q 'SELECT count(*) FROM emote_sets')"
echo "migrations: $migration"
[ "$accounts" -gt 0 ] || die "the dump holds no accounts"

# The file's name says when it was dumped; production knows what it had migrated by then, unless it is
# production that is broken.
taken=$(basename "$DUMP" | sed -nE 's/^cyextv-([0-9-]{10})T([0-9]{2})([0-9]{2})([0-9]{2})Z\..*/\1 \2:\3:\4+00/p')
want=""
if [ -n "$taken" ] && [ "$(docker inspect -f '{{.State.Running}}' cyextv-db 2> /dev/null)" = true ]; then
    want=$(docker exec cyextv-db sh -c \
        "psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -tAc \"SELECT coalesce(max(version), 0) FROM _sqlx_migrations WHERE installed_on <= '$taken'\"") || want=""
fi
if [ -n "$want" ]; then
    [ "$migration" -ge "$want" ] || die "the dump is at migration $migration, but the database was at $want when it was made"
else
    echo "note: not compared with production's migrations (cyextv-db doesn't answer here, or the file's name has no time)"
fi
echo "restore test passed: $DUMP"
