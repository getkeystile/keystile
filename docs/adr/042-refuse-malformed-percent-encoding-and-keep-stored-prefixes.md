# ADR 042: Refuse malformed percent-encoding in paths, and read stored prefixes without checking them again

- Status: Accepted
- Date: 2026-12-17

## Context

Decoding the unreserved percent-encodings around a stray `%` made new ones
(`/%7%41` gave `/%7A`, then `/z`), so normalizing a path was not idempotent.
The store ran every stored service and proposal through `Service.make` again
when it read them, so a prefix that passed when it was written could fail
when read, and one such row failed the vault's whole list, its proposals and
its proxy.

## Decision

A path, or a path prefix, with a `%` that two hex digits do not follow is
refused (400 or 422), as RFC 3986 section 2.1 has it; then normalizing is
idempotent. The store reads what was checked when it was written as it is
(`Service.of_stored`), and a row that does not decode is logged and left out
of lists; the proxy matches a disabled stand-in with its host, port and path
prefix, so a request it would take is refused and does not fall back to a
less specific service. `keystile doctor` lists such rows, and stored
prefixes that this version would refuse.

## Alternatives

- Normalize until nothing changes: a server that decodes once would read `/%7%41` as `/%7A`, not `/z`.
- Compare the raw bytes: `/%61dmin` would no longer meet a disabled `/admin`.
- Fail the whole list on a bad row, as before: one row stops a vault.
- Leave a bad row out of the proxy too: it could fall back to a less specific service's credentials.

## Consequences

- An agent that sends a stray `%` gets 400; correctly encoded paths do not change.
- A prefix written by an older version that this one refuses matches no request until a person changes it.
- A stricter check in a later version does not make stored rows unreadable.
