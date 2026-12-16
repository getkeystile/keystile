---
title: Store the data in PostgreSQL
sidebar:
  label: PostgreSQL
---

keystile can keep its data in PostgreSQL 13 or later instead of the data
directory. Use PostgreSQL to [run several servers](/keystile/deploy/several-servers/),
or to back up keystile with the rest of your databases.

## Before you begin

- A PostgreSQL database for keystile, and a role that can create tables in
  it. keystile creates its tables the first time, and changes them when a
  new version migrates the database.
- For a server on another machine, the certificate of the CA that signed
  the server's certificate.

## Give keystile the database URL

keystile reads the database's URL from a file, with `--database-url-file`.
There is no flag for the URL itself, because the process list would show
it. `init`, `server`, `ca`, `doctor` and `migrate-db` all take the file.

1. Read the URL into a shell variable. Nothing is shown while you paste it.

   ```sh
   read -rs DATABASE_URL
   ```

   The URL looks like this:

   ```
   postgresql://keystile:<password>@db.example.com/keystile?sslmode=verify-full&sslrootcert=/etc/keystile/db-ca.pem
   ```

2. Write it to a file readable by root only:

   ```sh
   printf '%s\n' "$DATABASE_URL" |
     sudo sh -c 'umask 077 && mkdir -p /etc/keystile && cat > /etc/keystile/database-url'
   unset DATABASE_URL
   ```

3. Run `keystile init` with the file, as in
   [Initialize keystile](/keystile/deploy/first-start/#with-postgresql).

`KEYSTILE_DATABASE_URL` works too. keystile empties the variable after
reading it, and `keystile run` does not pass it on to its command.

The password can also stay out of the URL. libpq reads it from `~/.pgpass`,
or from the file in `PGPASSFILE`.

## Secure the connection

For a server on another machine, use `sslmode=verify-full`, with
`sslrootcert` naming the CA that signed the server's certificate.
`keystile doctor` warns about any other `sslmode`.

For a server whose certificate a public CA signed, use
`sslrootcert=system`, and set
`SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`. The release binaries do
not know where the system keeps its CA certificates.

The release binaries cannot log in with Kerberos (GSSAPI).

keystile shows and logs the URL with `***` in place of its password.

## Run it under systemd

Pass the URL file as a credential, as the master password file is passed.
In the [systemd unit](/keystile/deploy/systemd/), add:

```ini
LoadCredential=database-url:/etc/keystile/database-url
```

Add `--database-url-file ${CREDENTIALS_DIRECTORY}/database-url` to
`ExecStart`. Leave out `Environment=KEYSTILE_DATA_DIR=...` and
`StateDirectory`.

## Move from the data directory to PostgreSQL

`keystile migrate-db` copies the data from the data directory to an empty
PostgreSQL database. The master password stays the same.

1. Stop the server. Rows that a running server writes during the copy are
   lost.
2. Count what will be copied, without copying anything:

   ```sh
   keystile migrate-db --data-dir /var/lib/keystile \
     --database-url-file /etc/keystile/database-url --dry-run
   ```

   It prints the rows of each table, then a total, with `***` in place of
   the password:

   ```
   ...
   audit_events         10
   Would copy 21 rows from /var/lib/keystile to postgresql://keystile:***@db.example.com/keystile?sslmode=verify-full&sslrootcert=/etc/keystile/db-ca.pem.
   ```

3. Copy the data:

   ```sh
   keystile migrate-db --data-dir /var/lib/keystile \
     --database-url-file /etc/keystile/database-url
   ```

4. Start the server with `--database-url-file`, and without the data
   directory.
5. Move the data directory where no server can open it. It stays as a copy
   of the moment you moved. In that copy, the tokens and sessions that you
   revoke after the move still work.

`migrate-db` refuses a database that is not empty. That includes a database
with other tables, and a keystile database of another version. It leaves
such a database as it is. The copy is one transaction, so a failure leaves
the database empty.

## Back up

Back up with `pg_dump -Fc`, and restore into an empty database with
`pg_restore`. As with SQLite, the backup holds the credentials encrypted. To
restore it, you need the master password that was in use when you took it.
See [Backups](/keystile/deploy/backups-and-upgrades/#backups) for what a
restore brings back.
