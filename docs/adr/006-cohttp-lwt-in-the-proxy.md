# ADR 006: Use cohttp-lwt for HTTP inside the proxy

- Status: Accepted
- Date: 2026-12-03

## Context

The proxy reads requests from a socket or a TLS session that it controls,
changes them and writes them to another. Dream's server cannot: it does not
expose the connection after `CONNECT`.

## Decision

Use cohttp-lwt (6.x) for the proxy's server side and its upstream client: it
parses and writes on any `Lwt_io` channels, so it works on top of keystile's
own TLS sessions, and its bodies are streams.

## Alternatives

- h1: its Lwt adapter expects to own the socket, so keystile's TLS sessions and the raw relay need more glue; and Dream already depends on its own fork, which makes two copies.
- A parser of keystile's own: HTTP/1.1 parsing is easy to get wrong in ways that become security bugs.

## Consequences

- It is slower than h1.
- keystile parses `CONNECT host:port` itself, since the request target is not a URI.
