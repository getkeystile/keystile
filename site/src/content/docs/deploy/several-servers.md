---
title: Run several servers
sidebar:
  label: Several servers
---

Several keystile servers can share one PostgreSQL database. A browser or an
agent can reach any of them, so no sticky sessions are needed.

## Before you begin

- A PostgreSQL database, as in [PostgreSQL](/keystile/deploy/postgresql/).
- An HTTP (L7) load balancer for the Web listener, and a TCP (L4) load
  balancer for the proxy.

## What the servers share

The servers share the users, the vaults, the sessions, the CA and the
request log. They also share the OpenID Connect logins and the OAuth
connections that wait for the provider. Revoking a session or an agent's
access takes effect on all of them at once.

OAuth refreshes and the trimming of the request log are coordinated through
the database. See
[OAuth credentials](/keystile/how-it-works/oauth-credentials/).

## Set up the servers

1. Run `keystile init` once, as in
   [Initialize keystile](/keystile/deploy/first-start/#with-postgresql).
2. Start every server with the same master password. Each one opens the
   data key with it.
3. Give every server the same flags. `--max-sessions-per-agent` matters
   most: the sessions are counted in the database, against the limit of the
   server that creates one.

The servers may start together. One applies the migrations, and the others
wait for it.

## Put load balancers in front

### The Web listener

Put an HTTP (L7) load balancer in front. It terminates TLS and adds
`X-Forwarded-For`, as in [Put keystile on the network](/keystile/deploy/network/).

- Name the load balancer with `--trusted-proxy` on every server.
- Start every server with `--secure-cookies`.
- Let a firewall open `--listen` to the load balancer only. Otherwise an
  agent that reaches a server directly can claim any address in
  `X-Forwarded-For`.

A TCP (L4) load balancer works too. Then every client has the load
balancer's address, and they share one limit on failed logins.

### The proxy

Agents connect to the proxy with CONNECT and keep the connection open, so
only a TCP (L4) load balancer fits. Give every server the load balancer's
address with `--proxy-public-address`. `keystile run` and the proxy URLs
then point agents to the load balancer.

## Limits are per server

Each server keeps these limits in its own memory, so they grow with the
number of servers:

- Failed logins, by client address and by email. With three servers, an
  attacker gets three times the attempts.
- `--proxy-max-connections`, `--proxy-max-connections-per-agent` and
  `--web-max-connections`. They protect each process, so per server is what
  they mean.

Each server also issues and caches its own leaf certificates for upstream
hosts, all from the same CA.

## Upgrade

Stop every server, then start the new version. An older server does not
open a database that a newer one migrated. See
[Upgrades](/keystile/deploy/backups-and-upgrades/#upgrades).
