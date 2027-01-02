---
title: Data model
---

For contributors: this page lists the tables of keystile's database, in
SQLite and in PostgreSQL. The migrations are in `lib/store/schema.ml`.

All IDs are random UUIDs (v4). Times are UTC, stored as RFC 3339 text of a
fixed width. Names (vault, service, agent) are slugs: 3 to 64 characters of `a-z`,
`0-9` and `-`, not starting or ending with `-`. Credential keys are
`UPPER_SNAKE_CASE`.

| Table | Columns | Notes |
|---|---|---|
| `schema_version` | `version` | Applied migrations. |
| `master_key` | `kdf`, `kdf_params`, `salt`, `wrapped_dek`, `created_at` | One row. The data key (DEK) wrapped by the key derived from the master password. |
| `ca` | `cert_pem`, `key_ciphertext`, `created_at` | One row. The CA key is encrypted with the DEK. |
| `users` | `id`, `email`, `password_hash`, `role`, `instance_role`, `created_at` | `instance_role`: `owner`, `member` or `no-access` (see [Users and roles](/keystile/how-it-works/authentication/#users-and-roles)). `role` is always `owner` and not read. |
| `ui_sessions` | `id`, `user_id`, `token_hash`, `created_at`, `last_seen_at`, `expires_at` | Web UI logins (cookie). |
| `user_identities` | `id`, `user_id`, `issuer`, `subject`, `email`, `created_at`, `last_login_at` | Identities at the OpenID Connect provider, linked to users. Unique `(issuer, subject)`. `email` is as the provider gave it when linked. |
| `identity_link_urls` | `id`, `user_id`, `token_hash`, `created_by`, `created_at`, `expires_at` | One-time link URLs (see [OpenID Connect](/keystile/how-it-works/authentication/#openid-connect)). Deleted when used or revoked, and when the owner who created it changes their password, revokes an API token, has an identity unlinked, is deleted or is no longer an owner. |
| `oidc_flows` | `key_hash`, `ciphertext`, `expires_at` | OpenID Connect logins that wait for the provider, and Web UI actions that wait to be confirmed, with their forms, sealed with the DEK (see [OpenID Connect](/keystile/how-it-works/authentication/#openid-connect) and [Confirming it is you](/keystile/how-it-works/web-ui/#confirming-it-is-you)). |
| `api_tokens` | `id`, `user_id`, `name`, `token_hash`, `created_at`, `last_used_at`, `expires_at` | For the API, the CLI and Terraform. `expires_at` may be null. |
| `vaults` | `id`, `name`, `unmatched_host_policy`, `created_at`, `updated_at`, `proposals_enabled` | Policy: `deny` (default) or `passthrough`. `proposals_enabled` is on by default. |
| `vault_members` | `vault_id`, `user_id`, `role`, `created_by`, `created_at` | A user's role on a vault: `admin`, `member` or `proxy` (see [Users and roles](/keystile/how-it-works/authentication/#users-and-roles)). The user who creates a vault becomes its admin. |
| `credentials` | `id`, `vault_id`, `key`, `kind`, `ciphertext`, `oauth_generation`, `created_at`, `updated_at` | Unique `(vault_id, key)`. `kind` is `static` or `oauth`. For `oauth`, `ciphertext` is the access token. `oauth_generation` keeps an OAuth credential's generation while it is static, so the generation never goes back when it is OAuth again. |
| `oauth_credentials` | `credential_id`, `token_url`, `client_id`, `token_auth`, `client_secret`, `scopes`, `refresh_token`, `expires_at`, `generation`, `lease_until`, `stopped`, `last_refreshed_at`, `last_error`, `last_error_at`, `created_at`, `updated_at`, `authorize_url` | What refreshes an OAuth credential's access token (see [OAuth credentials](/keystile/how-it-works/oauth-credentials/)). `client_secret` and `refresh_token` are encrypted with the DEK. `generation` and `lease_until` let one server refresh at a time. `last_error` is a short code. `authorize_url` is set for a credential that was connected. |
| `oauth_connect_flows` | `key_hash`, `user_id`, `ciphertext`, `expires_at` | OAuth credentials being connected, while the browser is at the provider, sealed with the DEK (see [OAuth credentials](/keystile/how-it-works/oauth-credentials/)). Approvals of proposals with an OAuth slot wait here too, under the hash of the state, then of the page's key. |
| `services` | `id`, `vault_id`, `name`, `host`, `port`, `path_prefix`, `auth`, `substitutions`, `substitution_headers`, `substitution_query_params`, `enabled`, `created_at`, `updated_at` | `auth`, `substitutions`, `substitution_headers` and `substitution_query_params` are JSON. Unique `(vault_id, name)`, and unique `(vault_id, host, port, path_prefix)`, so that two services never have the same rule. |
| `service_credentials` | `service_id`, `vault_id`, `key` | The credentials each service uses. A foreign key to `credentials` with `ON DELETE RESTRICT` keeps a credential in use from being deleted. |
| `agents` | `id`, `name`, `description`, `created_at`, `updated_at` | |
| `agent_vaults` | `agent_id`, `vault_id`, `created_at` | Which vaults an agent may use. |
| `run_tokens` | `id`, `name`, `agent_id`, `vault_id`, `token_hash`, `created_by`, `created_at`, `last_used_at`, `expires_at` | For `keystile run`: they can only create the sessions of one agent on one vault (see [Run tokens](/keystile/how-it-works/authentication/#run-tokens)). `expires_at` may be null. |
| `agent_tokens` | `id`, `agent_id`, `name`, `token_hash`, `created_by`, `created_at`, `last_used_at`, `expires_at` | For the proxy, on every vault that the agent has access to (see [Agent tokens](/keystile/how-it-works/authentication/#agent-tokens)). Deleted when revoked, and when the owner who created it is deleted or is no longer an owner. `last_used_at` is updated at most every 10 minutes; `expires_at` may be null. |
| `sessions` | `id`, `agent_id`, `vault_id`, `token_hash`, `created_by`, `created_at`, `expires_at`, `revoked_at`, `run_token_id`, `label` | Agents' sessions. `run_token_id` is the run token that created the session, if any. |
| `proposals` | `id`, `vault_id`, `agent_id`, `agent_name`, `session_id`, `session_label`, `status`, `services`, `credentials`, `message`, `created_at`, `expires_at`, `decided_by`, `decided_at`, `reason` | See [Proposals](/keystile/how-it-works/proposals/). `services` and `credentials` (the slots) are JSON, without values. |
| `request_logs` | see [Request log](/keystile/how-it-works/request-log/) | |
| `audit_events` | see [Record of changes](/keystile/how-it-works/record-of-changes/) | No foreign keys: a record stays when what it names is deleted. |
| `settings` | `key`, `value` | Log retention and other instance settings. |

Deleting a vault deletes its credentials, services, agents' access,
sessions and log rows (foreign keys with `ON DELETE CASCADE`). Deleting an
agent deletes its access, sessions, run tokens and agent tokens. Its log rows keep the
agent's name. Access, sessions and run tokens refer to the agent and the
vault by ID, so renaming either keeps them.

What else revokes sessions and run tokens is in
[What revokes a session](/keystile/how-it-works/authentication/#what-revokes-a-session).
Removing an agent's access to a vault, or deleting the agent, also expires
its waiting proposals there.
