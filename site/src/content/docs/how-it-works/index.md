---
title: How keystile works
sidebar:
  label: Overview
---

How keystile works: its parts, its data, the proxy's rules, and how agents
and owners authenticate. Running it is in [Deploying keystile](/keystile/deploy/).

## Purpose

An AI agent that calls HTTP APIs needs credentials, but an agent that holds a
credential can leak it: in a log, in a prompt, to a malicious page or package,
or to another tool. keystile keeps the credentials out of the agent's process.
The agent sends its HTTP traffic through keystile's proxy (`HTTPS_PROXY`), and
authenticates to the proxy with a short-lived session token. keystile matches
the destination of each request against the services of a vault, adds the
credential that the service names, and forwards the request. The agent only
ever holds the session token, which expires, can be revoked, and only works
through the proxy.

## Scope

### Included

- **Vaults** that group credentials, services and the agents allowed to use
  them.
- **Credentials**: named secret values, encrypted at rest.
- **Services**: rules that match a request by host, port and path, and say
  how to authenticate it: a header (bearer, basic, API key, or custom headers
  with templates), or the substitution of placeholders in the headers and
  query parameters that the service names, or in the body.
- **Agents** and **sessions**: an agent is an identity that is granted access
  to vaults. A session is a token for one agent and one vault, with an expiry.
  A run token lets `keystile run` create, and revoke, the sessions of one
  agent on one vault.
- **The proxy**: an HTTP proxy that intercepts TLS (`CONNECT`) with its own
  certificate authority, and also handles plain `http://` requests.
- **The CA**: created on first start, its key encrypted at rest. The
  certificate can be downloaded so that agents trust it.
- **Unmatched hosts**: per vault, requests to hosts that no service matches
  are either denied (the default) or forwarded without credentials.
- **Request log**: every request that goes through the proxy with a valid
  session, with the vault, agent, service, method, host, path, status and
  duration. Never credential values.
- **Users and the management API**: users log in to the Web UI, and use API
  tokens for the Web API, the CLI and Terraform.
- **Record of changes**: every change made through the Web API and the Web
  UI, who made it and how (see [Record of changes](/keystile/how-it-works/record-of-changes/)).
  Never values.
- **Web UI**: server-rendered HTML with htmx.
- **Storage**: SQLite, or PostgreSQL (see [Storage](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#storage)).
- **Encryption** of credentials and of the CA key with a key derived from a
  master password.
- **Proposals**: an agent proposes services and the credentials they need,
  without values; a member of the vault approves them in the Web UI (see
  [Proposals](/keystile/how-it-works/proposals/)).
- **Terraform provider**, in Go, that manages vaults, credentials, services,
  agents and their access through the Web API.

### Left out

Some features are left out on purpose:
WebSocket frame substitution, HTTP/2 to the proxy, long-lived agent tokens,
reading credential values back, a command-line interface for
administration, and others. The list, with the reasons, is in
[ADR 001](https://github.com/getkeystile/keystile/blob/main/docs/adr/001-scope-of-the-first-version.md).
