# ADR 031: Ship a small catalog of service templates

- Status: Accepted
- Date: 2026-12-14

## Context

Most services that people set up are the same few APIs, each with a header
name to look up. A template saves the lookup, but a wrong one sends a key
in the wrong header, and a long list goes stale.

## Decision

`catalog/services.json` holds templates for a static key in a fixed header
on one exact host, each with the provider's document on authentication; it
is embedded in the binary. A template fills the service form or a request
(`GET /api/v1/catalog`) and creates nothing; at most 30 entries.

## Alternatives

- Templates for OAuth, keys in the path or signed requests (SigV4): each needs more than a header, and an error there is harder to see.
- No catalog: every setup looks up the same headers again.
- Templates fetched from a URL: a server would trust a list that it does not ship.

## Consequences

- A test checks that every template is a service the Web API takes.
- Before each release, someone opens every `docs_url` and checks the header.
