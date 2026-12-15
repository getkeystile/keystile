---
title: PostgreSQL
---

keystile can keep its data in PostgreSQL 13 or later instead of the data
directory. Give the database's URL in a file readable only by keystile, with
`--database-url-file`, or in `KEYSTILE_DATABASE_URL`, which keystile empties
after reading it. The commands that open the database (`init`, `server`,
`ca`, `doctor`) take both; there is no flag for the URL itself, which the
process list would show.

```sh
printf 'postgresql://keystile:<password>@db.example.com/keystile?sslmode=verify-full&sslrootcert=/etc/keystile/db-ca.pem\n' \
  > /etc/keystile/database-url
chmod 600 /etc/keystile/database-url
keystile init --email you@example.com --database-url-file /etc/keystile/database-url
```

- The role needs to create tables in the database the first time, and when a
  new version migrates it.
- The password can stay out of the URL: libpq reads `~/.pgpass`, or the file
  in `PGPASSFILE`.
- Use `sslmode=verify-full` for a server on another machine, with
  `sslrootcert` naming the CA that signed the server's certificate;
  `keystile doctor` warns otherwise. For a public CA,
  `sslrootcert=system` with `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`
  works too: the release binaries do not know the system's default place.
  They cannot log in with Kerberos (GSSAPI).
- keystile shows and logs the URL with `***` for its password, and
  `keystile run` does not pass `KEYSTILE_DATABASE_URL` on to its command.
- Several servers can share the database: see
  [Several servers](/keystile/deploy/several-servers/).

To move from the data directory to PostgreSQL, stop the server, and copy the
database with `keystile migrate-db`. It takes the data directory as the other
commands do, and the URL as above:

```sh
keystile migrate-db --data-dir /var/lib/keystile \
  --database-url-file /etc/keystile/database-url --dry-run
keystile migrate-db --data-dir /var/lib/keystile \
  --database-url-file /etc/keystile/database-url
```

`--dry-run` counts the rows of each table and copies nothing. The PostgreSQL
database must be empty: one with tables of something else, or a keystile
database of another version, is refused and left as it is. The copy is one
transaction, so a failure leaves the database empty. The master password
stays the same. The data directory is not changed: it stays as a copy of the
moment it was moved, and starting the server without the URL goes back to
it, without what was written to PostgreSQL since. In that copy, the tokens
and sessions revoked after the move still work: once the server runs on
PostgreSQL, move the data directory where no server can open it. Rows that
a running server writes during the copy are lost, so stop it first.

With systemd, pass the file as a credential, like the master password:
`LoadCredential=database-url:/etc/keystile/database-url` and
`--database-url-file ${CREDENTIALS_DIRECTORY}/database-url`, without
`KEYSTILE_DATA_DIR` and `StateDirectory`.

Back up with `pg_dump -Fc`, and restore into an empty database with
`pg_restore`. As with SQLite, the backup holds the credentials encrypted, and
restoring it needs the master password that was in use when it was taken;
read the end of [Backups](/keystile/deploy/backups-and-upgrades/#backups) on what a restore brings back.
