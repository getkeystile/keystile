---
title: Record of changes
---

Each write of the store records what it changed in `audit_events`, in the
same transaction, so that a change and its record are written together or
not at all; once committed, the server logs one line for it
([ADR 026](https://github.com/getkeystile/keystile/blob/main/docs/adr/026-record-administrative-changes.md)). A row has:

`id`, `time`, `actor_kind` (`user`, `agent` for a run token or a session, or `system`),
`actor_id`, `actor_label` (the email or the agent's name), `auth_kind`
(`api_token`, `run_token`, `session`, `ui_session`, `password`, `oidc`, `system`),
`auth_id` (the API token's or run token's ID), `vault_id`, `vault_name`,
`action` (such as `vault.create`, `vault.join`, `member.role`,
`credential.set`, `session.create`, `user.log_in`), `target_kind`,
`target_id`, `target_name`, `proposal_id` (set on the records that
approving a proposal writes), `changes`.

`changes` is JSON, made from a list of fields for each kind of target, with
`{"from": ..., "to": ...}` for a field that changed: a service's name, host,
port, path prefix, auth type, credential keys and where substitutions apply;
a credential's key and `"value_set": true`; an OAuth credential's client
(token URL, client ID, authentication, scopes) and whether its secret and
refresh token were set, and `kind` when a credential changes between a value
and OAuth; a token's name and expiry; roles; settings; a proposal's services
(name, host, port, path prefix, credential keys) and slot keys, never the
agent's message. Proposals that expire are recorded as `system`
(`proposal.expire`, with the reason). The proxy's refreshes
of OAuth credentials are recorded as `system`: `credential.refresh` with the
new expiry, and `credential.refresh_stop` with the error code when refreshing
stops; a failure that may pass is not recorded. The Audit page and the
Activity tab leave out the `credential.refresh` rows unless a box is checked
(or the action is asked for by name), so that the refreshes do not bury the
changes people make; `credential.refresh_stop` is always shown. The Web API
returns every row, and `hide_refresh=true` leaves the refreshes out. Values
of credentials, passwords and tokens are never in it. An
owner joining a vault is `vault.join`, apart from `member.add`. Deleting a
user records `member.remove` in each of its vaults, and deleting an agent
`agent.revoke` in each vault it had access to, both with a `reason`. Saving a
setting unchanged records nothing.

Owners read all of it, and a vault's admins the part of their vault. Of a
vault an owner has not joined, `GET /api/v1/audit` and the Audit page show
the rows about what is inside it (`service.*`, `credential.*`,
`agent.grant`, `agent.revoke`, `session.*`, `run_token.*`, `proposal.*`)
with only the
time, the actor, the action, the vault and the target's kind: the target's
ID and name, `changes` and `proposal_id` are null, and the `target` filter
does not match
them. The vault's own rows (`vault.*`, `member.*`) are shown in full, as an
owner reads the members without joining. Once the vault is deleted, its rows
are shown in full. It is
kept 365 days by default (`audit_retention_days`, 30 to 3650), trimmed by
the job that trims the request log. Whoever can write to the database can
change or delete records; the record is not a defence against them.
