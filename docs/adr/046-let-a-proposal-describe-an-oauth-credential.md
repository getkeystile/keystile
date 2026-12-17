# ADR 046: Let a proposal describe an OAuth credential, connected on approval

- Status: Accepted
- Date: 2026-12-17

## Context

A team's members connect the same OAuth clients with the same URLs ([ADR 029](029-connect-oauth-credentials-with-urls-the-owner-gives.md)), and a typo shows only as a failed connect. [ADR 030](030-agents-propose-and-people-approve-in-the-web-ui.md) left OAuth out of proposals: the design notes of 0.1.0 warned that a token URL that an agent chooses gets the code, the PKCE verifier and the client secret, and so the provider's tokens, and advised taking URLs only from the catalog or from the person.

## Decision

A proposal's slot may give an OAuth client (`authorize_url`, `token_url`, `client_id`, `token_auth`, `scopes`), never a secret or a token; at most one per proposal, and not over an OAuth credential of the vault. The approval page shows both hosts as a service's host (ASCII, registrable domain in bold), and asks for a checked box when no OAuth credential of the vault uses the token URL, or (decided on 2026-12-17) was connected through the authorization URL, as ADR 030 does for an existing credential sent to a new host. The page also says when the slot replaces a static credential of the same key. The person enters the client secret and approves, after confirming it is them ([ADR 044](044-confirm-sensitive-actions-each-time.md)), and goes to the provider. No cookie is set: the state finds the flow, once; the callback keeps the code under a key that is only in its page, and that page's button, from the same user and UI session within 5 minutes, reads the proposal again, exchanges the code only if it has not changed, and approves in one transaction.

## Alternatives

- URLs only from the catalog or typed by the person: safe, but the person is back to typing them, which is what the proposal saves.
- A cookie for the flow, as ADR 029: a page on another port of the same host reads it.
- Asking for the password again on the callback: a second stop for an action already confirmed.

## Consequences

- A person who misreads a host sends the code, the verifier and the client secret, now and at every refresh, to the agent's host; the box and the bold domain are what stand in the way.
- A failed or abandoned connect, or a vault that changed meanwhile, approves nothing and keeps no credential; the provider may have issued tokens that are dropped.
- Approving with an OAuth slot needs `--public-url`, as connecting does.
