# ADR 013: Log in to the Web UI with OpenID Connect, checking ID tokens in keystile

- Status: Accepted
- Date: 2026-12-10

## Context

Owners want to log in to the Web UI with their identity provider, which is
not chosen yet, while keeping passwords as a way in.

## Decision

Support one generic OIDC provider found by discovery, with the authorization
code flow and PKCE, next to passwords. An identity (issuer and subject) logs
in only when an owner has linked it to a user, by logging in with the user's
password or with a one-time link URL; users are never created and never
matched by email. keystile checks ID tokens itself, RS256 and ES256 only,
with mirage-crypto. `--no-password-login` turns passwords off, HTTP Basic for
API tokens included; restarting without it is the way back in.

## Alternatives

- opam `oidc`: no release since 2024-12, and it accepts versions of `jose` that skip RSA signature checks.
- opam `jose`: two critical advisories for missing signature checks (GHSA-7jj9-6qwv-wpm7, OSEC-2026-19).
- Linking by email: some providers let users change their email.
- Turning passwords off in the UI's settings: a broken provider would lock owners out with no way back in the UI.

## Consequences

- No new library, but keystile owns the checks of ID tokens and their tests.
- Logging out ends only keystile's session, not the provider's.
- The table of linked identities has an issuer column, so more providers can be added later.
- [ADR 045](045-create-users-at-their-first-openid-connect-login.md) creates users at their first login, with a flag and a claim, still never by email.
- [ADR 052](052-check-access-again-when-saving.md) ends a link URL when its maker is no longer an owner.
