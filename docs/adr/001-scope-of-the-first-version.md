# ADR 001: Limit the scope of the first version

- Status: Accepted
- Date: 2026-12-03

## Context

keystile brokers credentials for AI agents through vaults, credentials,
services, agents and sessions. Each feature beyond that adds code that can
leak a secret, so the first version needs a limit.

## Decision

These features are left out:

- OAuth credentials with automatic refresh: need an OAuth client per provider, a callback endpoint and a refresh loop.
- WebSocket frame substitution: needs a WebSocket frame parser in the proxy.
- HTTP/2 between the agent and the proxy: every client falls back to `http/1.1`, the only protocol offered in ALPN.
- Long-lived agent tokens and the `X-Vault` header: a token that never expires defeats the point of sessions.
- Container isolation in `run`: running containers is not keystile's job.
- Invites, email (SMTP), sign-up restrictions: keystile has a few users, all created by an owner.
- Passwordless mode: the master password is the protection that keystile offers.
- Reading credential values back: fewer ways to read a secret means fewer ways to leak one.
- Tunable rate-limit profiles: keystile has fixed limits on login attempts and request bodies, and flags for connections.
- Telemetry: not needed.
- An administration CLI: administration is done with the Web API and Terraform, or in the UI.
- `migrate-db`: only useful once PostgreSQL is supported.
- External credential stores, OAuth for databases, SSH and MCP, hooks, access bundles: out of scope by decision.

## Consequences

- PostgreSQL came with [ADR 024](024-support-postgresql-besides-sqlite.md), and `migrate-db` after it; roles came with [ADR 025](025-roles-per-instance-and-per-vault.md), OAuth credentials with [ADR 027](027-oauth-credentials-refreshed-when-used.md): refreshing a pasted refresh token needs no client per provider; and proposals with [ADR 030](030-agents-propose-and-people-approve-in-the-web-ui.md), approved in the Web UI without tokens of their own.
- [ADR 045](045-create-users-at-their-first-openid-connect-login.md) creates users at their first OpenID Connect login, when the provider's ID token has a claim.
- Long-lived agent tokens came with [ADR 047](047-agent-tokens-for-agents-that-run-as-services.md), for agents that run as services; the `X-Vault` header stays out.
