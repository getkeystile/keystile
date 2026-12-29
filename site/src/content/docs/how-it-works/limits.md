---
title: Limits on connections
---

keystile limits the connections that each listener holds, the time that
each step may take, and the size of what it reads. Most limits are flags of
`keystile server`.

Both listeners answer before they know who is asking, so anyone who
reaches their ports can open connections. One process serves both, so
connections held open on one port could use up the file descriptors of the
other too. That is why each listener has limits of its own.

## The proxy

- At most 100 connections at once. Further connections wait in the listen
  queue until one closes. Each connection uses two file descriptors, one to
  the agent and one upstream.
- At most 64 connections at once for one agent, across all its sessions. So
  one agent cannot take every place. 64 is enough for a package manager's
  parallel downloads (uv opens 50), and leaves 36 for other agents.
- One more connection for an agent is refused with 429 and
  `too_many_connections`, rather than kept waiting, because it would hold a
  place while it waits. A connection counts for the agent of its first
  request.
- 10 seconds to send the headers of the first request on a new connection,
  before the agent has shown a token. A connection that never authenticates
  gives its place back quickly.
- 60 seconds to send the next request's headers on a kept-alive connection,
  and to finish the TLS handshake inside a tunnel. Then the connection is
  closed.
- 30 seconds to connect to the upstream, and 30 more for the TLS handshake
  with it. These are fixed.
- 600 seconds for the upstream to send its response headers. Then keystile
  answers 504 with `upstream_timeout`.

Bodies, event streams and WebSockets have no time limit, so a long download
or stream is not cut off.

## The Web listener

The Web listener serves the Web UI and the Web API.

- At most 32 connections at once, and as many again on the Unix socket of
  `--listen-socket`. Further ones wait in the listen queue.
- 30 seconds for each request to arrive and be answered, counted from when
  the connection opens or from the previous answer. This covers slow
  headers, slow bodies and idle kept-alive connections. Then the connection
  is closed.

When a listener is full, or `accept` fails, keystile logs a warning the
first time, and then at most once a minute. For the file descriptors that
the defaults need, see [Network](/keystile/deploy/network/).

## Sizes

These are fixed.

| What | Limit | Beyond it |
|---|---|---|
| A request body under `/api/` | 1 MiB | 413, before the body is read |
| A form of the Web UI | 64 KiB | 413, before the body is read |
| A body in which the proxy replaces placeholders | 1 MiB | 413, and the placeholders are not replaced |
| The status lines and headers of an upstream's response, with informational responses | about 64 KiB | 502 |
| A chunk's size line, or the trailer, in either direction | 128 KiB | 400 for the agent's request. The upstream's response [ends early](/keystile/how-it-works/proxy-flow/#messages-that-end-early). |

## Flags

| Flag | Default | Limits |
|---|---|---|
| `--proxy-max-connections` | 100 | Proxy connections at once. |
| `--proxy-max-connections-per-agent` | 64 | Proxy connections of one agent at once. |
| `--proxy-auth-timeout` | 10 s | The first request's headers on a new proxy connection. |
| `--proxy-header-timeout` | 60 s | The next request's headers, and the TLS handshake after `CONNECT`. |
| `--proxy-response-timeout` | 600 s | An upstream's response headers. |
| `--web-max-connections` | 32 | Web listener connections at once, and as many on the socket. |
| `--web-request-timeout` | 30 s | Each request to the Web listener. |
| `--max-sessions-per-agent` | 10 | Active sessions of one agent, across its vaults. See [Sessions](/keystile/how-it-works/authentication/#sessions). |
