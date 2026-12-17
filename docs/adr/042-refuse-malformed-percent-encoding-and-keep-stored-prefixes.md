# ADR 042: Refuse malformed percent-encoding in paths, and read stored prefixes without checking them again

- Status: Accepted
- Date: 2026-12-17

## Context

Around a stray `%`, normalizing a path was not idempotent (`/%7%41` gave `/%7A`, then `/z`), and the store checked every service again when it read it: a prefix that passed when written could fail when read, and one such row failed a vault's lists and its proxy.

## Decision

A path or a path prefix with a `%` that two hex digits do not follow is refused (400 or 422, RFC 3986 section 2.1), so normalizing is idempotent. Stored services and proposals are read without checks; their path prefix is only normalized, as requests are. A row that does not decode is logged and left out of lists, and the proxy matches a disabled stand-in for it, so its requests do not fall back to a less specific service. `keystile doctor` lists such rows and stored prefixes that this version would refuse or write otherwise.

## Alternatives

- Normalize until nothing changes: a server that decodes once would read `/%7%41` as `/%7A`, not `/z`.
- Keep a stored prefix unnormalized: `/%61dmin` from an older version would stop matching `/admin`, and its requests would fall back to another service.
- Fail the whole list on a bad row, or leave it out of the proxy too: one row stops a vault, or its requests fall back.

## Consequences

- An agent that sends a stray `%` gets 400; correctly encoded paths do not change.
- A prefix written by an older version matches as before; one with a stray `%` or a `..` segment makes its requests 400 until a person changes it.
- A stricter check in a later version does not make stored rows unreadable.
