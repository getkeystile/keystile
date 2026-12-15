# ADR 025: Give users a role on the instance and on each vault

- Status: Accepted
- Date: 2026-12-11

## Context

With one `owner` role, everyone who logs in can do everything, so a team
cannot let someone create agents or use one vault without handing over every
credential and setting.

## Decision

A user has a role on the instance (`owner`, `member`, `no-access`) and may be
a member of vaults (`admin`, `member`, `proxy`). Owners list and delete every
vault but see a vault's contents only after adding themselves to it, which is
recorded. A user created without a role has `no-access`. Agents stay
non-users. The role is a new column, `instance_role`, since widening the
`CHECK` of `role` means rebuilding `users`, whose deletion cascades.

## Alternatives

- Owners as admins of every vault: simpler, but one owner's token would read every vault's setup.
- Agents as users with roles: an agent with a token that manages keystile defeats the point of sessions.
- Groups from the OpenID Connect provider as roles: a provider's change would change permissions unseen.

## Consequences

- Each route states the least role it needs, and a test calls every route with every role.
- `role` stays `owner` in every row; only `instance_role` is read.
- The owners of an older database are members of no vault, and join the vaults they need.
