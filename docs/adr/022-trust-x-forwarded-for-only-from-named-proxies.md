# ADR 022: Read the client's address from X-Forwarded-For only from named proxies

- Status: Accepted
- Date: 2026-12-11

## Context

Login failures are limited per client address, and behind a reverse proxy
such as Caddy every client has the proxy's address, so one person's failures
lock everyone out. Dream reads neither `X-Forwarded-For` nor `Forwarded`.

## Decision

Read `X-Forwarded-For` only when the connection comes from a proxy named with
`--trusted-proxy`, as [Ways to authenticate](https://getkeystile.github.io/keystile/how-it-works/authentication/#ways-to-authenticate)
describes.

## Alternatives

- Trust `X-Forwarded-For` from any peer: anyone could choose their address and escape the limits.
- Take the leftmost entry: it is the one a client can forge.
- Read `Forwarded` (RFC 7239) as well: Caddy and nginx send `X-Forwarded-For` by default; it can be added when asked for.

## Consequences

- Without the flag nothing changes, and everyone behind a proxy shares its limits.
- The proxy listener never reads the header; agents connect to it directly.
