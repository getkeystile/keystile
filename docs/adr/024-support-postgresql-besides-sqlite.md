# ADR 024: Support PostgreSQL besides SQLite

- Status: Accepted
- Date: 2026-12-11

## Context

Teams that run keystile next to other services keep their data in
PostgreSQL, and want to back it up and run it as they do the rest. SQLite
stays the default for a person or a small team.

## Decision

Open a `postgresql://` URL with caqti's PostgreSQL driver, given by
`--database-url-file` or `KEYSTILE_DATABASE_URL`, never by a flag. Keep a
second list of migrations with the same versions, empty up to version 6,
which creates SQLite's tables of that version. Write transactions take one
advisory lock, so that they run one at a time as on SQLite.

## Alternatives

- SERIALIZABLE transactions with retries: every read-then-write would need a retry loop, for few writes.
- One list of migrations for both: SQLite's released ones cannot change, and the types differ (`BLOB`, `AUTOINCREMENT`).
- caqti-driver-pgx (pure OCaml): not in nixpkgs.

## Consequences

- A new migration is written twice, and a test checks that the columns match.
- The release binaries link libpq statically, without Kerberos.
- The tests run on both, with `checks.postgres`.
