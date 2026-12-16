---
title: Backups and upgrades
---

## Backups

The steps below are for SQLite; for PostgreSQL, see
[PostgreSQL](/keystile/deploy/postgresql/).

Back up the data directory. While the server runs, copy the database with
SQLite's online backup rather than copying the file:

```sh
sqlite3 /var/lib/keystile/keystile.db ".backup /backup/keystile.db"
```

With the container image, the database is in a volume that the host may not
reach (with Docker Desktop, volumes are inside a virtual machine), and the
image has no `sqlite3`. Take the backup from a throwaway container that has it, with the
volume attached; this one writes `keystile.db` to the current directory:

```sh
docker run --rm -v keystile-data:/data -v "$PWD":/backup alpine:3.23 \
  sh -c 'umask 077 && apk add --no-cache sqlite >/dev/null &&
         sqlite3 /data/keystile.db ".backup /backup/keystile.db"'
```

The backup holds the credentials encrypted, the hashes of passwords and
tokens, and the request log. Restoring it needs the master password that was
in use when it was taken.

To restore:

1. Stop the server.
2. Move `keystile.db-wal` and `keystile.db-shm` out of the data directory, if
   they are there. They are left behind when the server did not stop
   cleanly (a crash, `kill -9`), and SQLite would apply the old database's
   later writes from them to the restored one.
3. Replace `keystile.db` with the backup, owned by the server's user and
   readable only by it.
4. Start the server, with the master password that was in use when the
   backup was taken.

With the container image, do steps 2 and 3 in a throwaway container:

```sh
docker stop keystile
docker run --rm -v keystile-data:/data -v "$PWD":/backup:ro alpine:3.23 \
  sh -c 'mkdir /data/before-restore && mv /data/keystile.db* /data/before-restore/ &&
         install -o 65532 -g 65532 -m 600 /backup/keystile.db /data/keystile.db'
docker start keystile
```

The old files stay in `before-restore` in the volume until you remove them.

A restore also brings back what was changed after the backup: tokens revoked
since then work again, access that was removed is back, and changed passwords
are the old ones again. After a restore, look over the API tokens and the run
tokens, and revoke those that are not needed.

## Upgrades

Back up first. A new version migrates the database when it starts; an older
version does not open a database that a newer one migrated. The new
version's `keystile doctor` says whether it will migrate, without migrating.
