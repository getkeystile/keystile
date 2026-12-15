---
title: Limits on connections
---

Both listeners answer before they know who is asking, so anyone who reaches
their ports can open connections. One process serves both, so connections held
open on one port could use up the file descriptors of the other too. Each
listener has its own limits, set with flags of `keystile server`.

The proxy:

- At most 100 connections at once (`--proxy-max-connections`). Further
  connections wait in the listen queue until one closes. Each connection uses
  two file descriptors, one to the agent and one upstream.
- At most 64 connections at once for one agent, across all of its sessions
  (`--proxy-max-connections-per-agent`), so that one agent cannot take every
  place. That is enough for a package manager's parallel downloads (uv opens
  50) and leaves 36 for other agents. One more is refused with 429 and
  `too_many_connections`, rather than kept waiting, since it would hold a place
  while it waits. A connection counts for the agent of its first request.
- 10 seconds to send the headers of the first request on a new connection,
  before the agent has shown a token (`--proxy-auth-timeout`). A connection
  that never authenticates gives its place back quickly.
- 60 seconds to send the next request's headers on a kept-alive connection,
  and to finish the TLS handshake inside a tunnel (`--proxy-header-timeout`).
  Then the connection is closed.
- 600 seconds for the upstream to send its response headers
  (`--proxy-response-timeout`). Then keystile answers 504 with
  `upstream_timeout`.

Bodies, event streams and WebSockets have no time limit: a long download or
stream is not cut off.

The Web API and UI:

- At most 32 connections at once (`--web-max-connections`), and as many again
  on the Unix socket of `--listen-socket`. Further ones wait in the listen
  queue.
- 30 seconds for each request to arrive and be answered, counted from when the
  connection opens or from the previous answer (`--web-request-timeout`). This
  covers slow headers, slow bodies and idle kept-alive connections. Then the
  connection is closed.

When a listener is full, or `accept` fails, a warning is logged the first
time and then at most once a minute. The file descriptors that the defaults
need are in [deployment.md](/keystile/deploy/network/).

Errors that keystile itself returns to the agent are JSON:
`{"error": "host_not_allowed", "message": "...", "host": "...", "vault": "..."}`,
with a header `X-Keystile-Error` that carries the code, so that an agent can
tell them from upstream errors. When the vault takes proposals,
`host_not_allowed` also has `proposals_url`, the absolute URL where an agent
can propose a service ([Proposals](/keystile/how-it-works/proposals/)); it is built from
`--public-url`, else the Web API's address, with `0.0.0.0` turned into
`127.0.0.1` ([containers](/keystile/deploy/containers/)). An agent under
`keystile run` takes it only as a sign that the vault takes proposals, and
sends them to `KEYSTILE_ENDPOINT`.
