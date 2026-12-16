---
title: Back up and upgrade keystile
sidebar:
  label: Backups and upgrades
---

This page shows how to back up and restore the SQLite database, and how to
upgrade keystile. For PostgreSQL, see
[PostgreSQL](/keystile/deploy/postgresql/#back-up).

## Backups

A backup holds the credentials encrypted, the hashes of passwords and
tokens, and the request log. To restore it, you need the master password
that was in use when you took it.

### Back up the database

While the server runs, copy the database with SQLite's online backup. Do
not copy the file itself.

```sh
sqlite3 /var/lib/keystile/keystile.db ".backup /backup/keystile.db"
```

With the container image, the database is in a volume that the host may not
reach. With Docker Desktop, for example, volumes are inside a virtual
machine. The image has no `sqlite3` either. Take the backup from a throwaway
container that has `sqlite3`, with the volume attached. This command writes
`keystile.db` to the current directory:

```sh
docker run --rm -v keystile-data:/data -v "$PWD":/backup alpine:3.23 \
  sh -c 'umask 077 && apk add --no-cache sqlite >/dev/null &&
         sqlite3 /data/keystile.db ".backup /backup/keystile.db"'
```

### Restore the database

1. Stop the server.
2. If `keystile.db-wal` and `keystile.db-shm` are in the data directory,
   move them out. A server that did not stop cleanly leaves them behind.
   SQLite would apply the old database's writes from them to the restored
   one.
3. Replace `keystile.db` with the backup. Make it owned by the server's user
   and readable only by it.
4. Start the server with the master password that was in use when you took
   the backup.

With the container image, do steps 2 and 3 in a throwaway container:

```sh
docker stop keystile
docker run --rm -v keystile-data:/data -v "$PWD":/backup:ro alpine:3.23 \
  sh -c 'mkdir /data/before-restore && mv /data/keystile.db* /data/before-restore/ &&
         install -o 65532 -g 65532 -m 600 /backup/keystile.db /data/keystile.db'
docker start keystile
```

The old files stay in `before-restore` in the volume until you remove them.

### After a restore

A restore also undoes what changed after the backup:

- Tokens revoked since then work again.
- Access that was removed is back.
- Changed passwords are the old ones again.

Look over the API tokens and the run tokens, and revoke those that are not
needed.

## Upgrades

A new version migrates the database when it starts. An older version does
not open a database that a newer one migrated, so going back needs the
backup.

1. [Back up](#back-up-the-database) the database.
2. Install the new version the way you installed keystile:

   | Installed with | Upgrade with |
   |---|---|
   | The install script | Run it again. |
   | Homebrew | `brew upgrade keystile` |
   | mise | `mise upgrade github:getkeystile/keystile` |
   | A single binary | Download the new archive, and check it as before. |
   | The container image | A new tag of `ghcr.io/getkeystile/keystile`. |
   | Nix, as in [systemd](/keystile/deploy/systemd/#install-the-binary) | Run the `nix build` again. |

3. Run the new version's `keystile doctor`, with the server's options. It
   says whether the server will migrate the database, without migrating it:

   ```
   warn  database         schema version 12; keystile server migrates it to 13 when it starts: back it up first
                          fix: https://getkeystile.github.io/keystile/deploy/backups-and-upgrades/#backups
   ```

4. Restart the server. With
   [several servers](/keystile/deploy/several-servers/), stop them all
   first, then start the new version.
