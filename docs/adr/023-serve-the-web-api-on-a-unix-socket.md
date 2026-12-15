# ADR 023: Serve the Web API on a Unix socket for a reverse proxy on the same machine

- Status: Accepted
- Date: 2026-12-11

## Context

Behind a proxy on the same machine trusted by address
([ADR 022](022-trust-x-forwarded-for-only-from-named-proxies.md)), agents
there can connect directly and write any `X-Forwarded-For`.

## Decision

`--listen-socket` also serves the Web API and UI on a Unix socket with mode
0660 and the group of `--listen-socket-group`, and reads its `X-Forwarded-For`
without `--trusted-proxy`: the file decides who connects, and an agent running
as another user cannot. TCP stays for the command line and agents.

## Alternatives

- Name the socket in `--trusted-proxy` as well: a socket is only for a proxy, and a second step to forget gains nothing.
- Flags for the mode: 0660 with a group covers a proxy running as another user; anything wider would let agents in.
- A socket instead of TCP: `keystile run` and the agents call the Web API over TCP.

## Consequences

- The socket's directory must be keystile's (or root's) and writable by no one else; keystile refuses any other, since whoever can write there could put their own socket in its place.
- A socket left by a stopped server is replaced, and one that answers is an error.
