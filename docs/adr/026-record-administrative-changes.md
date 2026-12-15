# ADR 026: Record every change, in the transaction that makes it

- Status: Accepted
- Date: 2026-12-14

## Context

With roles, several people change a vault's services, credentials and
members, and an owner joins a vault to see inside. Without a record, nobody
can tell who sent a credential to a new host, or when.

## Decision

Every write of the store records itself in `audit_events`, in its own
transaction, as the actor that the Web API or the Web UI set for the request,
and the server logs a line once it commits. The record keeps fields from a
list for each kind of target, never values. Owners read all of it; a vault's
admins, its part. Of a vault they have not joined, owners see only who changed
what kind of thing and when, not the names and changes of what is inside it,
so that seeing inside still needs a join, which is recorded.

## Alternatives

- A record written by the route after the handler: a crash in between leaves a change unrecorded.
- Keeping request bodies: they hold credential values and passwords.
- A hash chain against tampering: whoever writes the database can rewrite the chain too.

## Consequences

- A test calls every route that writes, in the API and the UI, and checks that it left a record.
- The record does not stop someone who can write to the database; the server's log lines are a second copy.
- It is kept 365 days by default, 30 to 3650, trimmed with the request log.
