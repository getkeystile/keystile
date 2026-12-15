# ADR 029: Connect OAuth credentials with URLs that the owner gives

- Status: Accepted
- Date: 2026-12-14

## Context

Pasting a refresh token ([ADR 027](027-oauth-credentials-refreshed-when-used.md))
needs another tool to get one. Connecting through the provider's consent page
needs its authorization and token URLs, and a callback that any server on
the database can finish.

## Decision

The owner gives the authorization URL and the token URL with the client;
keystile keeps no list of providers. The flow (state, PKCE verifier, client)
waits in the database, sealed with the data key under the hash of a cookie's
key, and is deleted as it is taken.

## Alternatives

- A list of providers: goes stale, and each one's quirks (offline access, app kinds) end up in the URL anyway.
- Flows in memory: the browser may come back to another server.

## Consequences

- The owner looks up two URLs; extra parameters go in the authorization URL.
- Connecting needs `--public-url`, and the redirect URL registered at the provider.
- A provider that gives no refresh token cannot be connected.
