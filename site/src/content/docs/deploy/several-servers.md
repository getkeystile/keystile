---
title: Several servers
---

Servers on one PostgreSQL database share everything that matters: users,
vaults, sessions, the CA, OpenID Connect logins and OAuth connections that
wait for the provider, and the request log. A browser or an agent can reach any of them, so no
sticky sessions are needed, and revoking a session or an access takes effect
on all of them at once.

- Run `keystile init` once. Start every server with the same master
  password; each one opens the data key with it.
- Servers may start together: one applies the migrations, the others wait
  for it. To upgrade, stop them all, then start the new version: an older
  server does not open a database that a newer one migrated.
- The Web API and UI: put an HTTP (L7) load balancer in front, which
  terminates TLS and adds `X-Forwarded-For`, as in [Network](/keystile/deploy/network/). Name
  it with `--trusted-proxy` on every server, and use `--secure-cookies`. A
  TCP (L4) balancer works too, but then every client has the balancer's
  address for the limits on failed logins. Name only the balancer in
  `--trusted-proxy`, and let a firewall open `--listen` to the balancer
  alone: otherwise an agent that reaches a server directly can claim any
  address in `X-Forwarded-For`.
- The proxy: agents connect with CONNECT and keep the connection, so only a
  TCP (L4) balancer fits. Give every server the balancer's address with
  `--proxy-public-address`, so that `keystile run` and the proxy URLs point
  agents there.
- Give every server the same flags, `--max-sessions-per-agent` above all:
  the sessions are counted in the database, against the limit of the server
  that creates one.

The limits on login attempts and on connections are per server: each
server keeps them in its memory, so they grow with the number of servers.

- Failed logins, by client address and by email: with three servers, an
  attacker gets three times the attempts.
- `--proxy-max-connections`, `--proxy-max-connections-per-agent` and
  `--web-max-connections`: they protect each process, so per server is what
  they mean.

OAuth credentials are refreshed by one server at a time: the server that
takes the lease in the database asks the token endpoint, and the others use
the access token while it lasts or wait for the new one. A failure's pause
is in the database too, so no server asks again before it ends. Each
outcome raises the credential's generation, so that a server that was slow
cannot write over a newer token.

Each server also issues and caches its own leaf certificates for the
upstream hosts, all from the same CA, and fetches the provider's discovery
document and keys itself. Every server trims the request log every 15
minutes; the same delete run twice leaves the same rows.
