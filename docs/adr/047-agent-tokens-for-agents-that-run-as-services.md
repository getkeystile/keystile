# ADR 047: Give agents that run as services a token of their own, for every vault they have access to

- Status: Accepted
- Date: 2026-12-17

## Context

[ADR 001](001-scope-of-the-first-version.md) left out long-lived agent tokens, because a token that never expires defeats the point of sessions. But an agent that serves many people, such as a chat bot, keeps one vault per person: a session is for one vault and lasts 7 days at most, and only a member of a vault makes one, so such an agent needs an account in every vault, or a relay that cannot renew its header stops within a week ([#39](https://github.com/getkeystile/keystile/issues/39)).

## Decision

An owner makes an agent token (`ks_agent_...`) for an agent, shown once and stored as its SHA-256 hash; it works on every vault that the agent has access to, for the proxy only, and the vault part of the proxy URL picks the vault of each request. What sessions bring is kept by other means: the proxy checks the token and the agent's access to the vault on every request, in one query, so taking the access away stops it there at once, and each person still decides whether the agent may use their vault; the owner can give it an expiry, revoke it, and rotate it by making a second one before revoking the first; it stops when its owner is deleted or is no longer an owner; and the request log names it in each row. A vault that does not exist and one without access get the same 407.

## Alternatives

- Sessions of up to a year: still one per vault, made by someone in each vault.
- The `X-Vault` header: the proxy URL already names the vault, and every client can set it.
- A rotate route that replaces the secret: the agent fails until it has the new one; a second token gives the overlap.
- A Terraform resource: the token would sit in plain text in the state.

## Consequences

- A leaked agent token works on every vault of its agent until it is revoked or the access goes, not for 7 days at most; owners make it, and the request log shows its use.
- A shared agent stops at once when the owner who made its token leaves that role.
- The Web API does not take it: an agent with only an agent token cannot make proposals.
