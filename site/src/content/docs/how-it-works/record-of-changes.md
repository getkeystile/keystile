---
title: Record of changes
---

The record of changes says who changed what, when, and how they were
authenticated, for every change made through the Web API and the Web UI.
The Web UI shows it on the **Audit** page for all vaults, and on a vault's
**Activity** tab for one vault.

Each write of the store records what it changed in the same transaction. So
a change and its record are written together, or not at all. Once the
change is committed, the server also logs one line for it. For the reasons,
see
[ADR 026](https://github.com/getkeystile/keystile/blob/main/docs/adr/026-record-administrative-changes.md).

## What a record holds

Values of credentials, passwords and tokens are never recorded.

| Field | What |
|---|---|
| `id`, `time` | The record. |
| `actor_kind` | `user`, `agent` (with a run token or a session), or `system`. |
| `actor_id`, `actor_label` | Who: the user's email, or the agent's name. |
| `auth_kind` | `api_token`, `run_token`, `session`, `ui_session`, `password`, `oidc` or `system`. |
| `auth_id` | The API token's or run token's ID. |
| `vault_id`, `vault_name` | The vault, if any. |
| `action` | Such as `vault.create`, `vault.join`, `member.role`, `credential.set`, `session.create` or `user.log_in`. |
| `target_kind`, `target_id`, `target_name` | What changed. |
| `proposal_id` | The proposal, on the records that approving it writes. |
| `changes` | The fields that changed (below). |

`changes` is JSON, with `{"from": ..., "to": ...}` for each field that
changed. The fields are a fixed list for each kind of target:

- a service: its name, host, port, path prefix, auth type, credential keys,
  and where substitutions apply.
- a credential: its key, and `"value_set": true`.
- an OAuth credential: its client (token URL, client ID, authentication,
  scopes), whether its secret and refresh token were set, and `kind` when it
  changes between a value and OAuth.
- a token: its name and expiry.
- roles and settings.
- a proposal: its services (name, host, port, path prefix, credential keys)
  and the keys of its slots, with the URLs and client ID of an OAuth slot,
  never the agent's message.

Saving a setting unchanged records nothing.

## Actions to know

- An owner who joins a vault is recorded as `vault.join`, not
  `member.add`.
- Deleting a user records `member.remove` in each vault the user was in,
  with a `reason`.
- Deleting an agent records `agent.revoke` in each vault it had access to,
  with a `reason`.
- Agent tokens are recorded as `agent_token.create` and `agent_token.delete`,
  in no vault. Deleting a user, or taking an owner's role away, records
  `agent_token.delete` for each agent token that the user created, with a
  `reason`.
- Link URLs are recorded as `user.link_url` and `user.link_url_delete`, with
  their expiry, on the user they are for.
  Deleting a user, taking an owner's role away, changing one's own password,
  revoking an API token, or unlinking a user's account records
  `user.link_url_delete` for each unused link URL that the user created and
  that has not expired, with a `reason`.
- Proposals that expire are recorded as `system`, with `proposal.expire` and
  the reason.
- A sensitive action of the Web UI, a `PUT /api/v1/me/password` or a
  `PUT /api/v1/master-password` that was not confirmed (a wrong password, too
  many attempts, another user or an earlier login at the provider) is
  recorded as `user.reauth_fail`, with a `reason`, and changes nothing. See
  [Confirming it is you](/keystile/how-it-works/web-ui/#confirming-it-is-you).

The proxy's refreshes of OAuth credentials are recorded as `system`:

- `credential.refresh`, with the new expiry,
- `credential.refresh_stop`, with the error code, when refreshing stops.

A failure that may pass is not recorded. The **Audit** page and the
**Activity** tab leave out `credential.refresh` unless you check a box or
ask for that action by name, so the refreshes do not bury the changes that
people make. `credential.refresh_stop` is always shown. The Web API returns
every row, and `hide_refresh=true` leaves the refreshes out.

## Who can read it

Owners read all of it. A vault's admins read the part of their vault.

An owner who has not joined a vault sees its rows about what is inside it
(`service.*`, `credential.*`, `agent.grant`, `agent.revoke`, `session.*`,
`run_token.*` and `proposal.*`) with only:

- the time,
- the actor,
- the action,
- the vault,
- the target's kind.

The target's ID and name, `changes` and `proposal_id` are null, and the
`target` filter does not match these rows. This applies to
`GET /api/v1/audit` and to the **Audit** page.

The vault's own rows (`vault.*` and `member.*`) are shown in full, because
an owner reads the members without joining. Once the vault is deleted, all
its rows are shown in full.

## Retention

Records are kept 365 days by default. An owner sets 30 to 3650 days in the
settings (`audit_retention_days`). The job that trims the request log trims
the records too.

Whoever can write to the database can change or delete records. The record
is not a defence against them.
