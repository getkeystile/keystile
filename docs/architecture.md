# keystile architecture, for contributors

How keystile works, for the people who use and run it, is on the site:
[How keystile works](https://getkeystile.github.io/keystile/how-it-works/). This file keeps the
parts for contributors: the Web API's rules, storage, the Terraform
provider, the libraries, the development environment and the formal
specification.

## Web API

JSON over HTTP under `/api/v1`. Errors are
`{"error": "<code>", "message": "..."}` with the matching status code. Lists
are paginated with `?limit=` and an opaque `?cursor=`. Names are used in
paths, so that Terraform and people can address objects without looking up
IDs; renames are done with `PATCH`. A JSON body with a key that the route
does not read, at the top or in a nested object such as a service's `auth`,
is refused with 422 (`unknown field: <key>`), and so is a key given twice
(`duplicate field: <key>`) ([ADR 021](adr/021-reject-unknown-fields.md)).

Each route names the least role that may call it, in the route table of
`lib/web/api.ml` (see [Users and roles](https://getkeystile.github.io/keystile/how-it-works/authentication/#users-and-roles)): a role on the
instance, or a role on the vault in its path (with or without owners). The
routes of sessions and run tokens take any user, and check the role on the
vault named in the body or of the object. A test calls every route with each
role on the instance and on a vault, a run token, a session token and no
token. The pages of the Web UI have a table of their own, tested the same
way.

| Method and path | What it does |
|---|---|
| `GET /healthz` | `{"status": "ok"}`, or 503 while the database is unreachable. No auth. |
| `GET /api/v1/ca.pem` | The CA certificate. No auth. |
| `GET /api/v1/session` | For an agent's session token: the vault, its enabled services (name, host, port, path prefix) and the credential keys they use, the expiry, and `proposals_url` when the vault takes proposals. |
| `POST /api/v1/session/proposals`; `GET /api/v1/session/proposals/{id}` | For an agent's session token: propose services and credential slots, and read one's own proposal ([Proposals](https://getkeystile.github.io/keystile/how-it-works/proposals/)). |
| `GET /api/v1/catalog` | The service templates ([Catalog](https://getkeystile.github.io/keystile/how-it-works/services/)), for any user's API token or an agent's session token; a run token gets 403. |
| `GET, POST /api/v1/users`; `GET, PATCH, DELETE /api/v1/users/{id}` | Users. `POST` takes `instance_role` (`no-access` if left out), and `PATCH` changes it. The last owner cannot be deleted or given another role. `GET /api/v1/users/{id}` lists the user's identities. |
| `GET /api/v1/me/identities`; `DELETE /api/v1/me/identities/{id}` | The caller's identities at the OpenID Connect provider. Linking needs a browser. |
| `DELETE /api/v1/users/{id}/identities/{identity}` | Unlink a user's identity; ends the user's UI sessions. |
| `POST /api/v1/users/{id}/link-urls` | A one-time link URL for the user, returned once; 409 without a provider. |
| `PUT /api/v1/me/password` | Change one's own password. Revokes the user's other UI sessions; API tokens and run tokens stay valid. |
| `GET, POST /api/v1/tokens`; `DELETE /api/v1/tokens/{id}` | The caller's API tokens. `POST` returns the token once. It also accepts a user's email and password with HTTP Basic, so that the first token can be made without the Web UI; wrong passwords are limited as for logins, and Basic is refused with `--no-password-login`. |
| `GET, POST /api/v1/vaults`; `GET, PATCH, DELETE /api/v1/vaults/{vault}` | Vaults, including `unmatched_host_policy` and `proposals_enabled`. `GET /api/v1/vaults` lists every vault for an owner, and the vaults the user is a member of for the others. |
| `GET /api/v1/vaults/{vault}/credentials` | Keys and times, never values. |
| `PUT, DELETE /api/v1/vaults/{vault}/credentials/{key}` | Set (create or replace) or delete a value. |
| `GET, POST /api/v1/vaults/{vault}/services`; `GET, PUT, DELETE /api/v1/vaults/{vault}/services/{service}` | Services. |
| `GET /api/v1/vaults/{vault}/members`; `GET, PUT, DELETE /api/v1/vaults/{vault}/members/{user}` | A vault's members, by user ID or email. `PUT` takes `role` and adds the user or changes the role; `DELETE` removes the user and revokes what it made there. |
| `GET /api/v1/vaults/{vault}/proposals`; `GET /api/v1/vaults/{vault}/proposals/{id}` | The vault's proposals, oldest first, filtered by `status`, for its members. |
| `GET /api/v1/vaults/{vault}/logs` | Request log, filtered by `service`, `agent`, `status`, `since`, `until`. |
| `GET /api/v1/audit`; `GET /api/v1/vaults/{vault}/audit` | The record of changes: all of it for owners, a vault's part for its admins. Filtered by `actor`, `action`, `target`, `since`, `until`. |
| `GET, POST /api/v1/agents`; `GET, PATCH, DELETE /api/v1/agents/{agent}` | Agents. `GET /api/v1/agents` lists those that the user manages. |
| `GET /api/v1/agents/{agent}/vaults`; `PUT, DELETE /api/v1/agents/{agent}/vaults/{vault}` | An agent's access to vaults, of those the user is a member of. `DELETE` also deletes the agent's run tokens for the vault and revokes its active sessions there. |
| `GET, POST /api/v1/sessions`; `DELETE /api/v1/sessions/{id}` | Proxy sessions of the vaults the user is a member of; `POST` takes `agent`, `vault` and `ttl_seconds` and returns the token once with the proxy URL. `GET` filters by `agent` and `vault`. `POST` and `DELETE` also take a run token, for its own agent, vault and sessions. |
| `GET, POST /api/v1/run-tokens`; `DELETE /api/v1/run-tokens/{id}` | Run tokens of the vaults the user is a member of. `POST` takes `name`, `agent`, `vault` and `expires_in_seconds`, and returns the token once. `GET` filters by `agent`. `DELETE` also revokes the active sessions that the token created. |
| `PUT /api/v1/master-password` | Change the master password (current and new). |
| `GET, PATCH /api/v1/settings` | Log retention, the record's retention (`audit_retention_days`) and other instance settings. |

**OpenAPI**: `docs/openapi.yaml` (OpenAPI 3.1), written by hand and changed
together with the API. A test lists the
routes of the Dream router and fails if one is missing from the spec or the
other way round. The Terraform provider's client is written by hand against
the spec; generating OCaml or Go code from it is not worth a code generator
for this number of endpoints.

## Web UI

Dream serves HTML that the server renders with `lib/web/html.ml`, which
escapes every text and attribute value; htmx swaps fragments for forms,
deletions and the log. htmx, the stylesheet (`lib/web/assets/style.css`),
a small script (`lib/web/assets/ui.js`) and the icons
([docs/brand](brand/README.md)) are served by keystile itself
(embedded in the binary, at names that change with their content), not from
a CDN. No JavaScript build step and no web fonts. Every page works without
JavaScript: menus are `<details>`, the mobile side bar is a checkbox, and a
form that creates something opens at its `#anchor`. With JavaScript, htmx
(`hx-boost`) loads newer log rows every 10 seconds, and `ui.js` closes menus,
copies values, and asks before deletions in a dialog.
Every response has `X-Frame-Options: DENY` and `Content-Security-Policy:
frame-ancestors 'none'`, so that no other page, not even one on another port
of the same host, can frame the UI and have a person click in it.

The side bar has the vault group (a switch between vaults that keeps the tab,
then Services, Credentials, Access, Log, Members, Proposals with the number of pending ones, Activity, Vault settings) and the General group
(All vaults, Agents, Users, Audit, Settings), without the pages that the user's
role does not allow. The account menu at the top right has
the account page, the language, the theme and logging out.

The UI is in English and Japanese. A page is in the language chosen in the
account menu, or under the login form (kept in a cookie), else the best match
in the browser's `Accept-Language`, else English. The theme is light or dark
as chosen there (kept in the `keystile_theme` cookie), else it follows the
OS. Each language's words are a record
in `lib/web/i18n.ml`, so a language that lacks a message does not compile.
Messages that come from the store or from the validation shared with the Web
API are shown as they are, in English.

| Screen | Contents |
|---|---|
| Log in | The provider's button, and email and password unless turned off. |
| Link | For a link URL: the code from after `#`, which `ui.js` fills in, and a button to the provider. |
| All vaults | List with the number of services, credentials and agents of the vaults one is a member of; for an owner, the others too, marked as not joined; create a vault; join or delete one from its ⋯ menu. |
| Join | For an owner who opens a vault it is not a member of: a button to join as its admin. |
| Vault | Tabs: Services (list, create, edit, enable, disable, delete), Credentials (keys, set, delete; values cannot be read; OAuth credentials pasted or connected through the provider), Access (which agents have access, add, remove), Log (filters, newer rows loaded with htmx), Members (add, change the role, remove), Proposals (for members: the list, and a proposal's page to approve or reject it, see [Proposals](https://getkeystile.github.io/keystile/how-it-works/proposals/)), Activity (the vault's record of changes, for admins), Vault settings (unmatched host policy, proposals, rename, delete). |
| Service form | Host, port (empty means HTTPS on 443 only), path prefix, auth type with the fields of that type, substitutions and the headers and query parameters where they are replaced, enabled. Credential keys are chosen from the vault's keys. A new service can start from a template of the catalog, which fills the form and links the provider's document. |
| Agents | List; create an agent; delete one from its ⋯ menu or its page; an agent's vaults and active sessions; create a session (the token and the environment are shown once); revoke; run tokens (create, shown once; revoke). |
| Users | Users, their roles and their linked accounts; create (with a role), change the role, delete, create a link URL (shown once), unlink. |
| Account | Change password; API tokens (create, shown once; revoke); linked accounts (link, unlink). |
| Audit | The record of changes, filtered by who, what and on what. |
| Settings | Master password change, log retention, the record's retention, CA certificate download. |

## Request log

A row for each request that the proxy handles with a valid session, including
denied ones (a request without one gets 407 and no row):

`id`, `time`, `vault_id`, `agent_name`, `session_id`, `session_label` (the
session's label, if it has one), `method`, `scheme`,
`host`, `port`, `path` (as the agent sent it, without
the query), `service_name` (null when nothing matched), `decision`
(`injected`, `passthrough`, `denied`, `error`), `credential_keys` (names of
the credentials used, never values), `status` (sent to the agent),
`upstream_status`, `error`, `duration_ms`, `request_bytes`,
`response_bytes`.

The text that comes from the agent's request (`method`, `host`, `path`,
`error`, `session_label`, `service_name`) is kept as UTF-8 on both
databases: a byte that is not part of valid UTF-8, and a 0x00, is written as
`%XX`. PostgreSQL refuses such text, and a request must not stay out of the
log because of its bytes.

Retention: 7 days and 10,000 rows per vault by default, whichever is reached
first, set in the settings. A background job trims the table every 15
minutes.

## Record of changes

Each write of the store records what it changed in `audit_events`, in the
same transaction, so that a change and its record are written together or
not at all; once committed, the server logs one line for it
([ADR 026](adr/026-record-administrative-changes.md)). A row has:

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

## Storage

SQLite, or PostgreSQL 13 or later, through caqti
([ADR 024](adr/024-support-postgresql-besides-sqlite.md)). Migrations are
numbered SQL statements in the code (`lib/store/schema.ml`), applied at start
in a transaction, with a list for each database and the same version numbers.
PostgreSQL came at version 6: its versions 1 to 5 are empty, and its version
6 creates the tables as SQLite has them then. A test checks that both have the
same tables and columns. Another test holds the SHA-256 of each merged
version's SQL, for both databases, and fails when one changes: a pull
request that adds a version takes the next number on main and adds its
line.

SQLite: the database file is created with mode 0600, with WAL and foreign keys
on. The server keeps one connection to the database, as caqti uses one at a
time for SQLite, and does not replace it after some number of uses. The
journal mode is set once when the store opens, not on every connection. A
connection waits up to 5 seconds for a lock that another one holds (another
process on the same file, say), and transactions begin with
`BEGIN IMMEDIATE`, so that one that reads, then writes, waits for the write
lock at the start instead of failing with "database is locked" in the
middle.

PostgreSQL: the URL comes from `--database-url-file` or
`KEYSTILE_DATABASE_URL`, never from a flag that the process list would show;
keystile empties the variable after reading it, and `keystile run` does not
pass it on. The URL's password (in the user information, or the `password`
and `sslpassword` parameters) is replaced with `***` wherever keystile shows
or logs it, errors included. The server keeps up to 10 connections, each set
to READ COMMITTED in libpq's options, whatever the server's default. Write
transactions take one advisory lock (`pg_advisory_xact_lock`) when they
begin, so that they run one at a time as on SQLite, on any number of
connections: the checks that read, then write (the most active sessions, the
last owner) stay true. They begin and end with caqti's own calls, so that a
lost connection fails the transaction instead of being reconnected in the
middle of it. Migrations take another advisory lock (`pg_advisory_lock`):
of the servers that start together, one applies them, and the others wait
for it and find them applied. Text
that is compared as time or ordered is `COLLATE "C"`, and emails are unique
on `lower(email)`, which with that collation folds ASCII only, as SQLite's
`NOCASE` does.

Several servers can share a PostgreSQL database
([ADR 028](adr/028-run-several-servers-on-one-postgresql.md)): what decides
who may do what is in the database, and what each server keeps in memory
only limits or speeds up that server. The limits on failed logins and on
connections are per server, so they grow with the number of servers; leaf
certificates and the provider's discovery document and keys are cached by
each. See [Several servers](https://getkeystile.github.io/keystile/deploy/several-servers/).

`keystile migrate-db` copies a SQLite database into an empty PostgreSQL one.
It reads the file read-only, in one transaction, and needs it at the latest
schema version. Before it migrates the target, it looks at it without
writing: a keystile database of another version, or a schema with tables of
something else, is refused as it is, so that a wrong URL neither upgrades
another keystile's database nor adds tables to it. Then it migrates the
target, refuses it unless every table is empty, and writes every table in
one transaction, in the order of their foreign keys, then moves the sequence
of `request_logs.id` past the copied ids and compares the rows of each table.
The text of `request_logs` that came from requests goes through the
`%XX` escaping of the [request log](https://getkeystile.github.io/keystile/how-it-works/request-log/), for rows written before
it. Values are copied as bytes,
ciphertexts too, so the same master password opens the copy and the command
does not ask for it. The tables and the kinds of their columns are listed in
`lib/store/copy.ml`; a migration that adds a table or a column adds it there,
and a test compares the list with the schema.

## Terraform provider

`terraform-provider-keystile/`, a Go module with
[terraform-plugin-framework](https://github.com/hashicorp/terraform-plugin-framework).
It calls the Web API with an API token, so it sees what the token's user
may see: the vaults it creates make the user their admin, and a vault made
before needs the user to join it.

Provider configuration: `endpoint` (or `KEYSTILE_ENDPOINT`), `token` (or
`KEYSTILE_TOKEN`).

| Resource | Notes |
|---|---|
| `keystile_vault` | `name`, `unmatched_host_policy`, `proposals_enabled` (true by default, as on the server; false is advised, see [Proposals](https://getkeystile.github.io/keystile/how-it-works/proposals/)). |
| `keystile_credential` | `vault`, `key`, `value` (sensitive). The API never returns values, so the provider keeps the credential's `updated_at` in state: when it changes, the value was set outside Terraform, and the plan sets it again. A write-only `value_wo` attribute (Terraform and OpenTofu 1.11+) keeps the value out of state; changing `value_wo_version` sets it again. An `oauth` block sets an OAuth credential instead: `token_url`, `client_id`, `token_auth`, `scopes`, and the write-only `client_secret_wo` and `refresh_token_wo`. The endpoint may rotate the refresh token, so a change to the block needs a new `refresh_token_wo_version` (and a refresh token that works), and changing between a value and `oauth` sets the credential again in place (replacing it would first delete it, which a service that uses it refuses). The fields the API shows are read back, so a change outside Terraform shows in the plan. |
| `keystile_service` | `vault`, `name`, `host`, `port`, `path_prefix`, `auth` (nested), `substitutions` (list), `substitution_headers`, `substitution_query_params`, `enabled`. |
| `keystile_agent` | `name`, `description`. |
| `keystile_agent_vault_access` | `agent`, `vault`. Renaming the agent or the vault updates it in place and keeps the run tokens and sessions; moving it to another agent or vault, or destroying it, takes the old access away with them. The provider keeps the IDs of the agent and the vault in its private state to tell the two apart. |
| `keystile_vault_member` | `vault`, `user` (email), `role`. Changing the role or renaming the vault updates it in place; moving it to another vault, or destroying it, removes the user from the old vault and revokes what the user made there. The provider keeps the vault's ID in its private state. |

| Data source | Notes |
|---|---|
| `keystile_vault` | Read a vault by name. |
| `keystile_ca_certificate` | The CA certificate in PEM, to distribute to machines that run agents. |
| `keystile_user` | Read a user by email (`id`, `instance_role`); needs an owner's token. |

The resources keep the IDs of the vaults, agents and services that they name
in their private state. When one is renamed outside Terraform, the next
refresh finds it by its ID and puts its current name in the state, and
destroying deletes what is there under that name; only an object whose ID is
gone counts as deleted outside Terraform. The plan then shows the rename as a
change back to the configuration's name, in place; an apply with a name that
is of no object fails before changing anything. Change the configuration to
the new name, or rename with Terraform.

A credential or a service whose `vault` changes is updated in place too, as
an access or a member is: when the vault has the same ID, it was renamed and
only the state changes; otherwise it is made in the new vault and then
deleted from the old one, and taken away from the new one again if that is
refused. A credential's move changes nothing and fails when the new vault
already has its key, and when a service of the old vault uses it (that
service, moved first, would not find the credential in its new vault): a
credential and its services move together with `-replace` on all of them.
An OAuth credential moves only with a new refresh token, as when its `oauth`
block changes, since the endpoint may have rotated the one in the
configuration.

All resources support `terraform import`. Sessions, users, roles on the
instance, API tokens and run tokens are not managed by Terraform: sessions
are short-lived, users and API
tokens are needed before Terraform can run, and a run token would sit in the
state while it belongs only on the machine of the agent.

Tests: unit tests for the conversion between the API and the schema, and
acceptance tests (`TF_ACC=1`) that start a real `keystile server` built in
the same CI run. The acceptance tests run with OpenTofu from nixpkgs (the
`tfacc` dev shell), which needs no exception for unfree packages, as Terraform
would.

The server normalizes some values: the case of a service's host, the
percent-encodings of its path prefix, and the order of the places of a
substitution (`in` is a set). The provider keeps the configuration's spelling
when the server's value is the same after normalization, so that plans show no
change.

## Libraries

The lower bounds of the OCaml libraries are in `dune-project`, and the
flake provides them (see [Development environment](#development-environment)).
Why each was chosen is in [the ADRs](adr/README.md).

| Use | Libraries |
|---|---|
| Concurrency | Lwt ([ADR 004](adr/004-lwt.md)) |
| Web API and UI | Dream, htmx ([ADR 005](adr/005-dream-dream-html-and-htmx.md)); the UI's HTML with `lib/web/html.ml` ([ADR 033](adr/033-write-the-ui-html-with-a-module-of-its-own.md)) |
| HTTP in the proxy | cohttp, cohttp-lwt-unix, http ([ADR 006](adr/006-cohttp-lwt-in-the-proxy.md)) |
| TLS | tls, tls-lwt, ca-certs ([ADR 007](adr/007-ocaml-tls.md), [ADR 019](adr/019-the-cli-calls-the-web-api-with-ocaml-tls.md)) |
| Certificates | x509, mirage-crypto-ec ([ADR 008](adr/008-x509-and-ecdsa-p256.md)) |
| Database | caqti, caqti-lwt, caqti-driver-sqlite3, caqti-driver-postgresql ([ADR 009](adr/009-sqlite-through-caqti.md), [ADR 024](adr/024-support-postgresql-besides-sqlite.md)) |
| Cryptography | mirage-crypto, mirage-crypto-rng, kdf (scrypt), digestif ([ADR 010](adr/010-scrypt-and-mirage-crypto.md)); mirage-crypto-pk and mirage-crypto-ec for ID tokens ([ADR 013](adr/013-log-in-with-openid-connect.md)) |
| Other | cmdliner (command line), logs and fmt (logging), yojson (JSON), ptime (time), base64, uri, ipaddr and domain-name, a dune rule that embeds htmx, the stylesheet and the script |
| Tests and formatting | alcotest, alcotest-lwt, qcheck-core, qcheck-alcotest, ocamlformat (version pinned in `.ocamlformat`) |

## Development environment

Everything comes from the Nix flake (`flake.nix`, pinned by `flake.lock`):
OCaml, the OCaml libraries, ocamlformat, Go, TLC (the `tla` dev shell) and
OpenTofu (the `tfacc` dev shell), and CI runs the same flake (see
[ADR 002](adr/002-nix-flake-development-environment.md)). The opam file is
generated from `dune-project`, for publishing to opam.

nixpkgs lags behind opam for two of the libraries: it has Dream
1.0.0~alpha8 and caqti 2.3, and keystile needs Dream 1.0.0 and caqti 3
(Dream 1.0.0 needs caqti 3). An overlay in the flake builds these versions;
it goes once nixpkgs catches up (see [dependencies.md](dependencies.md)).

## Formal specification

The rules of the proxy are written in TLA+ in [`spec/`](../spec/README.md)
and checked with TLC in CI, while users change services, grants, members,
sessions and the policy as agents send requests; its README lists the
invariants.

Why TLA+, and the other methods compared, are in
[ADR 003](adr/003-tla-plus-for-the-proxy-rules.md).
