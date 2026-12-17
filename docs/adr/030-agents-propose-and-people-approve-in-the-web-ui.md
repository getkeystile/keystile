# ADR 030: Let agents propose services, and people approve them in the Web UI

- Status: Accepted
- Date: 2026-12-14

## Context

An agent refused at a host knows which API it needs; the person who can add
the service does not. Asking in a chat loses the host, the header and the
place for the key, and a key pasted into the chat reaches the agent.

## Decision

An agent's session sends a proposal: services, and slots that name the
credentials to create, never a value. A member of the vault approves it in
the Web UI, entering the values there; the Web API only lists and reads
proposals, and there are no approval tokens. A proposal waits 24 hours, at
most 5 per agent and 20 per vault, and expires when the agent loses access.
Services that use an OAuth credential cannot be proposed (a slot may describe one since [ADR 045](045-let-a-proposal-describe-an-oauth-credential.md)), nor can
`enabled` or substitutions, which a person sets. Proposals are on
by default; a vault managed with Terraform turns them off.

## Alternatives

- Approval tokens, or approving through the Web API: a token an agent could reach could approve its own proposal.
- Values in the proposal: the agent would hold the secret that keystile keeps from it.
- Off by default: the agent's refusal would point nowhere in most vaults.

## Consequences

- The proxy's refusal of a host names `proposals_url` when the vault takes proposals.
- The approval page asks for a checked box when a service sends a key to a new destination, covers another service, moves one, opens a host without credentials, or sends a key differently; approving checks the page's version and the services again in one transaction.
- An approved proposal changes services outside Terraform's state, hence the advice to turn them off there.
