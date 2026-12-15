# ADR 009: Store the data in SQLite, through caqti

- Status: Accepted; PostgreSQL added by [024](024-support-postgresql-besides-sqlite.md)
- Date: 2026-12-03

## Context

keystile stores its vaults, credentials, users, tokens and request log, for a
person or a small team.

## Decision

Use SQLite through caqti, which gives one API for SQLite and PostgreSQL and
which Dream already depends on. Not PostgreSQL: one instance with SQLite fits
the expected use, and several instances would need more (shared caches of
certificates, rate limits per instance).

## Alternatives

- sqlite3-ocaml: SQLite only, and blocking calls need to be moved off the Lwt thread by hand.
- petrol (typed queries on caqti): young, with a small user base, and another layer to learn.

## Consequences

- Queries are strings checked only at run time; tests cover them.
- The queries are SQL that both databases accept, so adding PostgreSQL is a matter of a second set of migrations and testing.
- Backups: [Backups and upgrades](https://getkeystile.github.io/keystile/deploy/backups-and-upgrades/#backups).
