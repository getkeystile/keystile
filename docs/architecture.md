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
vault named in the body or of the object. A role that the handler of a write
checks by itself is in the table too (`And_handler`), and a write without
that check fails. A test calls every route with each
role on the instance and on a vault, a run token, a session token and no
token. The pages of the Web UI have a table of their own, tested the same
way.

A change is judged by the access at the time it is saved: the transaction
that writes it checks the token or the UI session and the role again. If
they no longer hold, it writes nothing, and the answer is the one of a
request without them (401, 403, 404, or 422 for a vault named in the body) ([ADR 052](adr/052-check-access-again-when-saving.md)).

| Method and path | What it does |
|---|---|
| `GET /healthz` | `{"status": "ok"}`, or 503 while the database is unreachable. No auth. |
| `GET /api/v1/ca.pem` | The CA certificate. No auth. |
| `GET /api/v1/session` | For an agent's session token: the vault, its enabled services (name, host, port, path prefix) and the credential keys they use, the expiry, and `proposals_url` when the vault takes proposals. |
| `POST /api/v1/session/proposals`; `GET /api/v1/session/proposals/{id}` | For an agent's session token: propose services and credential slots, and read one's own proposal ([Proposals](https://getkeystile.github.io/keystile/how-it-works/proposals/)). |
| `GET /api/v1/catalog` | The service templates ([Catalog](https://getkeystile.github.io/keystile/how-it-works/services/)), for any user's API token or an agent's session token; a run token gets 403. |
| `GET, POST /api/v1/users`; `GET, PATCH, DELETE /api/v1/users/{id}` | Users. `POST` takes `instance_role` (`no-access` if left out), and `PATCH` changes it. The last owner cannot be deleted or given another role. `GET /api/v1/users/{id}` lists the user's identities. |
| `GET /api/v1/me/identities`; `DELETE /api/v1/me/identities/{id}` | The caller's identities at the OpenID Connect provider. Linking needs a browser. Unlinking ends the caller's UI sessions and the unused link URLs they created. |
| `DELETE /api/v1/users/{id}/identities/{identity}` | Unlink a user's identity; ends the user's UI sessions and the unused link URLs they created. |
| `POST /api/v1/users/{id}/link-urls` | A one-time link URL for the user, returned once; 409 without a provider. It stops working when the caller changes their password, revokes an API token, has an identity unlinked or is no longer an owner. |
| `GET /api/v1/link-urls`; `DELETE /api/v1/link-urls/{id}` | The unused link URLs for all users, for owners only; the answer leaves out `url`. `DELETE` revokes a link URL, with 404 if it was already used or revoked, or expired. |
| `PUT /api/v1/me/password` | Change one's own password. Revokes the user's UI sessions and the unused link URLs they created; API tokens, run tokens and agent tokens stay valid. Wrong passwords are limited as for logins. |
| `GET, POST /api/v1/tokens`; `DELETE /api/v1/tokens/{id}` | The caller's API tokens. `POST` takes `name` and `expires_in_seconds`, and returns the token once. It also accepts a user's email and password with HTTP Basic, so that the first token can be made without the Web UI; wrong passwords are limited as for logins, and Basic is refused with `--no-password-login`. Left out or null, `expires_in_seconds` means no expiry; 0, a negative number, or an expiry after the year 9999 gets 422, here and for the other tokens. `DELETE` also ends the unused link URLs the caller created. |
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
| `GET, POST /api/v1/agents/{agent}/tokens`; `DELETE /api/v1/agents/{agent}/tokens/{id}` | Agent tokens, for owners only. `POST` takes `name` and `expires_in_seconds`, and returns the token once. The Web API does not take an agent token. |
| `GET, POST /api/v1/run-tokens`; `DELETE /api/v1/run-tokens/{id}` | Run tokens of the vaults the user is a member of. `POST` takes `name`, `agent`, `vault` and `expires_in_seconds`, and returns the token once. `GET` filters by `agent`. `DELETE` also revokes the active sessions that the token created. |
| `PUT /api/v1/master-password` | Change the master password (current and new). Wrong master passwords are limited as in the Web UI. |
| `GET, PATCH /api/v1/settings` | Log retention, the record's retention (`audit_retention_days`) and other instance settings. |

**OpenAPI**: `docs/openapi.yaml` (OpenAPI 3.1), written by hand and changed
together with the API. A test lists the
routes of the Dream router and fails if one is missing from the spec or the
other way round. The Terraform provider's client is written by hand against
the spec; generating OCaml or Go code from it is not worth a code generator
for this number of endpoints.

## Web UI, request log and record of changes

They are pages of How keystile works on the site:
[Web UI](https://getkeystile.github.io/keystile/how-it-works/web-ui/),
[Request log](https://getkeystile.github.io/keystile/how-it-works/request-log/) and
[Record of changes](https://getkeystile.github.io/keystile/how-it-works/record-of-changes/).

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
last owner, the access of [ADR 052](adr/052-check-access-again-when-saving.md)) stay true. They begin and end with caqti's own calls, so that a
lost connection fails the transaction instead of being reconnected in the
middle of it. Migrations take another advisory lock (`pg_advisory_lock`):
of the servers that start together, one applies them, and the others wait
for it and find them applied. Text
that is compared as time or ordered is `COLLATE "C"`, and emails are unique
on `lower(email)`, which with that collation folds ASCII only, as SQLite's
`NOCASE` does.

Services and the services of proposals are checked when they are written,
not when they are read back
([ADR 042](adr/042-refuse-malformed-percent-encoding-and-keep-stored-prefixes.md)):
`Service.of_stored` parses the host pattern, normalizes the path prefix as
requests are (so a prefix that an older version stored unnormalized matches
as before), and keeps the rest as stored, so a stricter check in a later
version does not make a row unreadable. A row
that still does not decode (its JSON, say) is logged and left out of lists,
and the proxy matches a disabled stand-in for it; reading that one row fails.
`keystile doctor` lists such rows, and stored path prefixes that the current
version would refuse or write otherwise.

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
instance, API tokens, run tokens and agent tokens are not managed by
Terraform: sessions are short-lived, users and API
tokens are needed before Terraform can run, and a run token or an agent
token would sit in the state in plain text while it belongs only with the
agent.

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
| TLS | tls, tls-lwt, ca-certs ([ADR 007](adr/007-ocaml-tls.md), [ADR 019](adr/019-the-cli-calls-the-web-api-with-ocaml-tls.md), [ADR 048](adr/048-refuse-tls-keys-under-2048-bits.md)) |
| Certificates | x509, mirage-crypto-ec ([ADR 008](adr/008-x509-and-ecdsa-p256.md)) |
| Database | caqti, caqti-lwt, caqti-driver-sqlite3, caqti-driver-postgresql ([ADR 009](adr/009-sqlite-through-caqti.md), [ADR 024](adr/024-support-postgresql-besides-sqlite.md)) |
| Cryptography | mirage-crypto, mirage-crypto-rng, digestif ([ADR 010](adr/010-scrypt-and-mirage-crypto.md)); OpenSSL for scrypt ([ADR 051](adr/051-compute-scrypt-with-openssl-one-at-a-time.md)); mirage-crypto-pk and mirage-crypto-ec for ID tokens ([ADR 013](adr/013-log-in-with-openid-connect.md)) |
| Other | cmdliner (command line), logs and fmt (logging), yojson (JSON), ptime (time), base64, uri, ipaddr and domain-name, a dune rule that embeds htmx, the stylesheet and the script |
| Tests and formatting | alcotest, alcotest-lwt, qcheck-core, qcheck-alcotest, kdf (to compare scrypt), ocamlformat (version pinned in `.ocamlformat`) |

## Development environment

Everything comes from the Nix flake (`flake.nix`, pinned by `flake.lock`):
OCaml, the OCaml libraries, ocamlformat, Go, TLC (the `tla` dev shell) and
OpenTofu (the `tfacc` dev shell), and CI runs the same flake (see
[ADR 002](adr/002-nix-flake-development-environment.md)). The opam file is
generated from `dune-project`, for publishing to opam.

## Formal specification

The rules of the proxy are written in TLA+ in [`spec/`](../spec/README.md)
and checked with TLC in CI, while users change services, grants, members,
sessions and the policy as agents send requests; its README lists the
invariants.

Why TLA+, and the other methods compared, are in
[ADR 003](adr/003-tla-plus-for-the-proxy-rules.md).
