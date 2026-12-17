# ADR 044: Confirm sensitive actions in the Web UI each time

- Status: Accepted
- Date: 2026-12-17

## Context

A UI session cookie can leave the browser: cookies do not keep to a port, so a page on another port of the same host gets it, and so can an extension or a bug. The cookie alone then gave everything its user could do, such as moving a credential to a new host or making an API token.

## Decision

The Web UI's actions that can send a credential to a new host, make a token or give more access wait, tied to the user and the UI session, for 5 minutes, until the user gives their password or logs in at the OpenID Connect provider again, each time. The provider is asked with `prompt=login` and `max_age=0`; an ID token without `auth_time`, or with one from before the browser left, is refused with the reason, with no fall back to `iat`, and such users confirm with their password. This works whatever way the cookie leaked. The page shows the action, and the sensitive routes and the confirmation take only forms sent from the UI's own origin (`Sec-Fetch-Site`, else `Origin`), so another page cannot send an action for the user to confirm; after the provider, the action is done only by the user's button, whose key is in the page and in no cookie.

## Alternatives

- A time after a confirmation when no other is asked: whoever steals the cookie in that time gets it too.
- Serving the UI at a host name that agents cannot guess: browsers differ on `*.localhost`, and the name ends up in documents and histories.
- Documents only (HTTPS, a public host name and `--secure-cookies`): right for servers, too heavy for keystile on a laptop; given as well, not instead.

## Consequences

- Every sensitive action takes one more step; the Web API, with tokens, does not change.
- Users of a provider that does not give `auth_time` need a password to do these actions; with `--no-password-login`, the way out is to restart the server for a while without it.
