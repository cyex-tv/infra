# Backups

`backups/backup.sh` runs every night at 03:30. `sudo scripts/finish-setup.sh` schedules it, asks for
the off-host bucket and makes the keys.

| What | On this host | Off-host |
|---|---|---|
| the database | `/var/backups/cyextv/cyextv-<time>.dump`, 14 days | `<remote>/cyextv-<time>.dump.age`, 14 days, encrypted with age |
| the pictures, private originals included | the folder itself (`CDN_DATA_DIR` in `compose.env`, else `/srv/cyex-tv/cdn/data`) | `<remote>/pictures`, files and names encrypted by rclone: `now` is the folder as it was last night, `gone/<time>` is what was removed or replaced that night, for 14 days |

- Nothing leaves the host unencrypted. What has no key yet isn't copied, and the night counts as
  failed. So does one with a `backup.env` that can't be read, has a line that isn't `NAME=value`, or
  names no remote. To keep everything on this host, leave `CYEXTV_BACKUP_REMOTE=` in it with nothing after.
- Every step runs even when an earlier one failed. A night in which all of them worked writes its time
  into `/var/lib/cyextv-check/backup-ok`; `monitoring/check.sh` alerts when that is over 26 hours old.
  `/var/log/cyextv-backup.log` says what went wrong.
- The newest dump is never removed, however old it is, so failing nights can't delete the last one.
- A dump without a single account isn't kept and the night counts as failed, so an emptied database doesn't
  push out the last good dump. When only another table was emptied nothing notices: compare the counts of
  the monthly restore test with the last ones (`docs/restores.md`).
- When over half of the pictures went since the last copy, nothing is copied and the night counts as
  failed, until somebody looks: usually the folder is wrong or its disk isn't mounted. If they were meant
  to go, run `backups/backup.sh --fewer-pictures` once.
- While `tv-s3` is stopped the pictures aren't copied either, so a restore of them can take longer than a
  night.
- The visitor count's secret and marks of the day are left out of the dump.
- `backups/backup.sh --dump-only` makes the dump on this host and nothing else. `scripts/deploy.sh` does that
  before a deploy that can't be taken back (`docs/deploy.md`, "Rolling back").
- Not backed up: the env files in `env/`. Keep their values in your password manager. A new server can't
  start without them, and `CYEX_TV_CODES_KEY` can't be made again.

Restoring: `docs/restore-production.md`. The monthly test: `docs/restores.md`.

## A backup of your own instead

If a backup of your own copies the database and the pictures, private originals included, off this server,
say so in `check.env`:
```
CYEXTV_BACKUP_ELSEWHERE=yes
```
`finish-setup.sh` writes it when you skip the off-host bucket and answer `yes` to the question after it. The
`backup` check is then off: only your own backup can tell you that it failed. `finish-setup.sh` makes no
backup and doesn't schedule one. `scripts/prelaunch.sh` has one WARN line about it, because it
can't see your backup. The line counts only while `backup.env` names no `CYEXTV_BACKUP_REMOTE`: with one,
this repo's backup is in use, and is scheduled and checked as usual.

`tv-db` is only on the network `cyextv-database`, `tv-s3` only on `cyextv-storage`. A backup that runs in a
container and reaches them by name has to be on those. One that uses `docker exec cyextv-db` or
`127.0.0.1:7070` needs neither.

## The two keys

`finish-setup.sh` shows each one once. Both belong in your password manager, never in a repo or a chat.
Without them nobody can read the off-host copies, you included. It first asks for keys you have already:
press Enter, except on a new server that takes over the copy of an old one.

| Key | Opens | Also on the server? |
|---|---|---|
| the age private key, `AGE-SECRET-KEY-1...` | the dumps | no. The server only has the public half, `CYEXTV_BACKUP_AGE_RECIPIENT`, and can't read its own off-host dumps |
| the pictures' password, 64 characters | the pictures | yes, in `backup.env`: it is needed every night |

To replace the age key, empty `CYEXTV_BACKUP_AGE_RECIPIENT` in `backup.env` and run
`finish-setup.sh` again. Keep the old private key until the last dump made for it is gone, 14 days later.
To replace the pictures' password, remove the old copy (`rclone purge "$CYEXTV_BACKUP_REMOTE/pictures"`,
with the settings loaded as below), empty `CYEXTV_BACKUP_CRYPT_REMOTE` in `backup.env` and run
`finish-setup.sh` again: the new password can't read what the old one wrote.

## A lock on the dumps

Whoever gets hold of the server could also delete its off-host dumps. A lock in Cloudflare stops that:
1. **R2 object storage**, the backup bucket, **Settings**, **Bucket lock rules**, **Add rule**.
2. Name `dumps`, prefix `cyextv-`, retention **13 days**. Not 14: the nightly clean-up deletes them then.
3. **Save changes**.

Leave `pictures/` without a lock: the nightly copy has to move files in there.

## Plain copies from before

Copies made before the keys were set up are not encrypted. `scripts/prelaunch.sh` says when there are
any left. After the first complete night (or a `finish-setup.sh` that ended without a problem), see what
is there and remove it, as the user whose crontab has the backup (`sudo bash` first when that is root):
```bash
set -a; . /srv/cyex-tv/infra/env/backup.env; set +a
rclone lsf --files-only --include 'cyextv-*.dump' "$CYEXTV_BACKUP_REMOTE"    # plain dumps
rclone size "$CYEXTV_BACKUP_REMOTE/cdn"                                      # the plain pictures
rclone delete --max-depth 1 --include 'cyextv-*.dump' "$CYEXTV_BACKUP_REMOTE"
rclone purge "$CYEXTV_BACKUP_REMOTE/cdn"
```
