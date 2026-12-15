# ADR 027: Refresh OAuth credentials in the proxy, when they are used

- Status: Accepted
- Date: 2026-12-11

## Context

Many APIs take OAuth access tokens that expire within hours. A static
credential needs a person to paste a new token each time. ADR 001 left OAuth
out for its provider clients and callback; refreshing a pasted refresh token
needs neither.

## Decision

An OAuth credential keeps the access token as its value, and the refresh
token, client and token URL encrypted beside it. The proxy refreshes the
access token when a request is about to use it and it expires within 5
minutes. Servers take a lease in the database, and each write is
conditional on the generation it read. Only the status and the RFC 6749
error code of a failure are kept; the endpoint's text is dropped.

## Alternatives

- Refreshing in the background: needs a scheduler on every server, for credentials that may not be used.
- Refreshing on an upstream's 401: the request body may be on its way and cannot be sent again.
- A lock in memory: does not hold across servers on PostgreSQL.

## Consequences

- Refreshing does not change `updated_at`, so Terraform sees no change.
- A server that stops between the endpoint's answer and the write loses a rotated refresh token; the owner sets it again.
- The token endpoint is reached as an upstream is: system trust, no private addresses unless allowed.
