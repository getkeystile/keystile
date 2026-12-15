# ADR 016: Check the setup with keystile doctor, without fixing it

- Status: Accepted
- Date: 2026-12-10

## Context

A wrong setup shows up late and far from its cause: an agent sees only a
tunnel error, and a server stops weeks later on a master password that was
changed. People and agents need one command that says what is wrong and how
to fix it.

## Decision

`keystile doctor` checks the agent's side under `keystile run` and the
server's side otherwise, with the same options as `keystile server`. It opens
the database read-only (it does not change it, but SQLite may create `-wal`
and `-shm`), checks the master password only when given, tries
TLS through the proxy without sending a request, prints no secret, and exits
with 3 when a check fails. `keystile run` passes `KEYSTILE_ENDPOINT` for it.
It changes nothing: each check gives a fix for a person to apply.

## Alternatives

- `doctor --fix`: it would change modes, files or the database behind the owner's back.
- Opening the database as the server does: that would migrate it under a running older server.
- Asking for the master password: doctor runs where nobody answers prompts.

## Consequences

- The checks of the server need the server's options, so the two commands share them.
- A new kind of setup needs a new check, and its fix text kept in step with the docs.
