# Restoring production

For when the live database is lost or damaged, or the pictures are. Plan an hour or two.

- **The database:** every step in order. Step 6 only if the pictures are lost too.
- **Only the pictures:** steps 6 and 7. The site goes on running.
- **The whole server:** start with the last section.

A dump takes everything back to the night it was made, decisions included: sign-ins that were ended
work again, blocks and takedowns are undone, people who deleted their account have it back. Steps 5
and 8 put that right, so don't leave them out.

Commands run on the server, as a user in the docker group, all in one terminal: later steps use what
step 2 sets. Where they are joined with `&&`, one that fails stops the rest, and nothing is lost: read what
it says, put that right and paste the same block again.

## 1. Say it, then stop what writes
Post in the announcements channel (`docs/incidents.md`). Then:
```bash
cd /srv/cyex-tv/infra
scripts/compose.sh stop web api events worker
```
With offline screens set up, add `tv-media-worker`. The database and the CDN go on running. Until step 7
the alerts will say that services don't answer.

If somebody broke in, replace every secret in `env/` before anything starts again
(`docs/incidents.md`, Security incidents).

## 2. Choose the dump
```bash
sudo ls -l /var/backups/cyextv
```
Take the newest one from before the damage; the time in the name is UTC. Put its name into the first line:
```bash
N=cyextv-2026-12-28T033000Z.dump
mkdir -m 700 -p ~/restore && sudo install -m 600 -o "$USER" "/var/backups/cyextv/$N" ~/restore/
D=~/restore/$N
T=$(sed -E 's/^cyextv-(.{10})T(..)(..)(..)Z.*/\1 \2:\3:\4+00/' <<< "$N")
echo "$T"; backups/restore-test.sh "$D"
```
`D` is now a copy that only you can read and the nightly clean-up can't take, and `T` is its time. The last
line tries the dump. If the counts it prints are too low, take an older one. If none here is good, fetch one
from off the host (last section, 4), paste this block without the line that has `install`, and go on here.

## 3. Keep what is there
The damaged database is the only place that knows what happened since the dump. Never restore over it,
and don't delete it before everything works.

**If `tv-db` still answers,** save it, and write down what was done since the dump:
```bash
docker exec cyextv-db sh -c 'pg_dump --format=custom --no-owner -U "$POSTGRES_USER" "$POSTGRES_DB"' > ~/restore/damaged.dump
docker exec -i cyextv-db psql -U cyextv -d cyextv --csv -v t="$T" > ~/restore/since.csv <<'SQL'
SELECT created_at, action, target_kind, target_id, actor_account_id, before_json, after_json
  FROM audit_log
 WHERE created_at > :'t' AND (action NOT LIKE 'set.%' OR action LIKE 'set.editor%')
 ORDER BY created_at;
SQL
docker exec -i cyextv-db psql -U cyextv -d cyextv -tA -v t="$T" > ~/restore/deletions.sql <<'SQL'
SELECT format('UPDATE accounts SET deleted_at = %L, erase_after = %L WHERE id = %L AND deleted_at IS NULL;',
              deleted_at, erase_after, id)
    || format(' DELETE FROM webhooks WHERE channel_id IN (SELECT id FROM channels WHERE account_id = %L);', id)
  FROM accounts
 WHERE deleted_at > :'t' AND erase_after IS NOT NULL;
SQL
```

**If it doesn't start,** see why first:
```bash
scripts/compose.sh logs --tail 20 tv-db; df -h /var/lib/docker
```
A full disk (`No space left on device`) stops Postgres and damages nothing. Make room (`docker builder prune`
frees the most) and start it again: `scripts/compose.sh up -d tv-db`. If it answers now, go to step 7: there
is nothing to restore.

Otherwise put its data aside and let a new, empty database be made:
```bash
scripts/compose.sh rm -sf tv-db
docker volume create cyextv-db-damaged
docker run --rm -v cyextv-db:/from:ro -v cyextv-db-damaged:/to postgres:17-alpine \
    sh -c 'test ! -e /to/complete && cp -a /from/. /to/ && diff -rq /from /to && touch /to/complete' \
  && docker volume rm cyextv-db
scripts/compose.sh up -d tv-db
```
The old volume goes only once the copy is the same, file by file; the block then prints `cyextv-db` on a
line of its own. If the copy doesn't fit, make room and paste the block again. If a file can't be read, the
disk is failing: leave it all as it is and move to another server (last section).

## 4. Restore it
Next to the database that is there, damaged or new and empty. Then the two swap names:
```bash
docker exec cyextv-db dropdb -U cyextv --if-exists cyextv_restored \
  && docker exec cyextv-db createdb -U cyextv cyextv_restored \
  && docker exec -i cyextv-db pg_restore --no-owner --no-acl --exit-on-error -U cyextv -d cyextv_restored < "$D" \
  && docker exec -i cyextv-db psql -U cyextv -d postgres -v ON_ERROR_STOP=1 <<'SQL'
BEGIN;
ALTER DATABASE cyextv RENAME TO cyextv_damaged;
ALTER DATABASE cyextv_restored RENAME TO cyextv;
COMMIT;
SQL
```
It worked when the last line is `COMMIT`; without it nothing was swapped. `being accessed by other users` means
that a service still runs (step 1). The database from before stays, as `cyextv_damaged`.

## 5. End every sign-in and token
Before the api starts, so that nothing that was ended works even for a minute:
```bash
docker exec -i cyextv-db psql -U cyextv -d cyextv < backups/after-restore.sql
```
It prints how many of each it ended. Everyone signs in again; developers make new API keys.

Where the services have their own database role (`docs/database-role.md`), hand it the restored tables, or
no service can read them. In a new Postgres this also makes the role, with the password that is in the env
files:
```bash
db/app-role.sh
```

Then the people who asked for their account to be deleted since the dump, if step 3 could write them down:
```bash
docker exec -i cyextv-db psql -U cyextv -d cyextv -v ON_ERROR_STOP=1 < ~/restore/deletions.sql
```

## 6. The pictures, only if they are lost
Skip this when the folder is fine. It is newer than the dump, and that does no harm.

As root, because the folder is root's:
```bash
cd /srv/cyex-tv/infra && sudo bash
```
See first whether the copy can be read:
```bash
set -a; . env/backup.env; set +a
rclone lsf "${CYEXTV_BACKUP_CRYPT_REMOTE}now"
```
This has to print `cyex-tv-cdn/`. Don't go on without it:
- Nothing at all: the pictures' password in `backup.env` is wrong. rclone leaves out names it can't read, and
  would copy nothing without an error. Empty `CYEXTV_BACKUP_CRYPT_REMOTE` there, run
  `scripts/finish-setup.sh`, which asks for the password, and paste this block again.
- `didn't find section in config file`: the remote is in your own user's rclone settings. Run
  `export RCLONE_CONFIG=/home/<you>/.config/rclone/rclone.conf` and paste this block again.

Then copy. `now` is the folder as it was last night:
```bash
scripts/compose.sh stop worker tv-cdn tv-s3
rclone copy --progress "${CYEXTV_BACKUP_CRYPT_REMOTE}now" /srv/cyex-tv/cdn/data \
  && scripts/compose.sh up -d --force-recreate tv-s3 tv-s3-init tv-cdn
```
(Another folder if `CDN_DATA_DIR` in `env/compose.env` names one.) If the copy breaks off, paste the block
again: it goes on where it was.

What was removed since that night has its files back now. This lets the worker delete them once more as soon
as it runs. If the last good backup is older than a day, take more than 2 days:
```bash
docker exec -i cyextv-db psql -U cyextv -d cyextv <<'SQL'
UPDATE jobs SET state = 'queued', attempts = 0, run_after = now()
 WHERE state = 'done' AND kind IN ('files.delete', 'avatar.delete') AND updated_at > now() - interval '2 days';
SQL
exit
```
`gone/<time>` next to `now` has what went from the folder that night, mostly on purpose. Copy from there only
what was deleted by mistake.

## 7. Start, and look
```bash
scripts/compose.sh up -d
scripts/smoke.sh
```
The api first runs the migrations the dump doesn't have. Sign in, open your sets, and look at
`scripts/compose.sh ps` once more after five minutes.

## 8. Put right what happened since the dump
Go through `~/restore/since.csv`. Without it, use what you know: the abuse mailbox, the alerts, Stripe, Polar.

| What | How it is after the restore | What to do |
|---|---|---|
| Staff roles (`role.unassigned`, `role.updated`) | whoever lost a role has it back | take it away again at `/admin/roles`, first of all |
| Editors, webhooks, developer apps (`account.editor_removed`, `set.editor_removed`, `developer_app.revoked`) | removed ones are back | revoke the apps again at `/admin/apps`; ask the owners in the announcement to look at their editors and webhooks |
| Blocks and address restrictions (`account.restriction_placed`, `ip.restriction_placed`) | new ones are gone, lifted ones are back | set them again at `/admin/users` |
| Takedowns (`emote.taken_down`) | the emote is listed again without its picture, and the same picture can be uploaded again | take it down again: that also blocks the picture again |
| Removed profile pictures and offline screens (`account.avatar_removed`, `account.offline_screen_removed`) | as with takedowns | remove them again |
| Deletion requests (`account.deletion_scheduled`) | done in step 5. Without `deletions.sql` those accounts are live again | say it publicly: "If you deleted your account after <time>, please do it again." |
| Payments, refunds and subscriptions | orders paid since are open again, refunds are undone, and orders begun since are unknown | see below |
| Redeem codes (`code.redeemed`) | codes used since can be used again | switch off the ones made for one person |

**Stripe,** where new payments go. In Stripe's dashboard: Developers, Webhooks, the cyex.tv endpoint. Use
**Resend** on every event since `T`, oldest first, one by one. Do it soon, as it may not
be offered for old events; where it isn't, go by the payment itself. The rest is as for Polar below, with
Stripe's payments since `T` in place of its orders.

**Polar,** for those who still renew there. In Polar's dashboard: Settings, Webhooks, the cyex.tv endpoint, Deliveries. Use **Redeliver**
on every delivery since `T`, oldest first. The api counts each event once, so repeating one it knows
does nothing. That settles every order and subscription the dump knows.

An order that was *begun* after the dump isn't in the database, and its events are ignored. In Polar open
Orders since `T` and compare with `/admin/shop`: for each one that is missing, give the buyer what they
paid for at `/admin/grants`, or refund it in Polar. A subscription begun since shows up in the audit log as
`shop.subscription_order_unknown`: refund it, or grant the days.

## 9. Afterwards
- Write it down: a row in `docs/restores.md` and a page in `docs/incidents/`.
- Within 14 days delete the damaged copies and the notes; they hold data of people who were erased since:
  ```bash
  docker exec cyextv-db dropdb -U cyextv --if-exists cyextv_damaged
  docker exec cyextv-db dropdb -U cyextv --if-exists cyextv_restored
  docker volume rm cyextv-db-damaged      # only there after "doesn't start"
  rm -r ~/restore
  ```

## The server is gone
1. Set up a new one (`docs/deploy.md`) with the env files from your password manager. Leave the tunnel for 5.
2. If `backup.env` is lost too, let `sudo scripts/finish-setup.sh` write it again. First make a new token for
   the backup bucket in Cloudflare (**R2**, **Manage API tokens**, Object Read & Write, that bucket only). The
   script asks for the bucket, the token's keys and the pictures' password. For the dumps it may make a new
   key; the old one still opens the old dumps. Its own backup fails, as there is nothing here yet.
3. Stop the services, as in step 1.
4. Fetch the dump. On your own computer, with rclone set up for the backup bucket, because the age
   private key never goes onto a server:
   ```bash
   rclone copy <remote>/cyextv-<time>.dump.age .
   age -d -i key.txt -o cyextv-<time>.dump cyextv-<time>.dump.age      # key.txt: the age private key
   ssh <server> mkdir -m 700 -p restore
   scp cyextv-<time>.dump <server>:restore/
   rm key.txt cyextv-<time>.dump
   ```
5. On the server set `N`, `D` and `T` as in step 2, without the line that has `install`: the dump is in
   `~/restore` already. Then steps 4 to 9, with step 6; the database that the setup made is the one that is
   moved aside. Point the tunnel at the new server (`docs/tunnel.md`) before the `smoke.sh` in step 7.
