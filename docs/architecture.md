# keystile architecture

How keystile works: its parts, its data, the proxy's rules, and how agents
and owners authenticate. Running it is in [deployment.md](deployment.md).

## Purpose

An AI agent that calls HTTP APIs needs credentials, but an agent that holds a
credential can leak it: in a log, in a prompt, to a malicious page or package,
or to another tool. keystile keeps the credentials out of the agent's process.
The agent sends its HTTP traffic through keystile's proxy (`HTTPS_PROXY`), and
authenticates to the proxy with a short-lived session token. keystile matches
the destination of each request against the services of a vault, adds the
credential that the service names, and forwards the request. The agent only
ever holds the session token, which expires, can be revoked, and only works
through the proxy.

## Scope

### Included

- **Vaults** that group credentials, services and the agents allowed to use
  them.
- **Credentials**: named secret values, encrypted at rest.
- **Services**: rules that match a request by host, port and path, and say
  how to authenticate it: a header (bearer, basic, API key, or custom headers
  with templates), or the substitution of placeholders in the headers and
  query parameters that the service names, or in the body.
- **Agents** and **sessions**: an agent is an identity that is granted access
  to vaults. A session is a token for one agent and one vault, with an expiry.
  A run token lets `keystile run` create, and revoke, the sessions of one
  agent on one vault.
- **The proxy**: an HTTP proxy that intercepts TLS (`CONNECT`) with its own
  certificate authority, and also handles plain `http://` requests.
- **The CA**: created on first start, its key encrypted at rest. The
  certificate can be downloaded so that agents trust it.
- **Unmatched hosts**: per vault, requests to hosts that no service matches
  are either denied (the default) or forwarded without credentials.
- **Request log**: every request that goes through the proxy with a valid
  session, with the vault, agent, service, method, host, path, status and
  duration. Never credential values.
- **Users and the management API**: users log in to the Web UI, and use API
  tokens for the Web API, the CLI and Terraform.
- **Record of changes**: every change made through the Web API and the Web
  UI, who made it and how (see [Record of changes](#record-of-changes)).
  Never values.
- **Web UI**: server-rendered HTML with htmx.
- **Storage**: SQLite, or PostgreSQL (see [Storage](#storage)).
- **Encryption** of credentials and of the CA key with a key derived from a
  master password.
- **Proposals**: an agent proposes services and the credentials they need,
  without values; a member of the vault approves them in the Web UI (see
  [Proposals](#proposals)).
- **Terraform provider**, in Go, that manages vaults, credentials, services,
  agents and their access through the Web API.

### Left out

Some features are left out on purpose:
WebSocket frame substitution, HTTP/2 to the proxy, long-lived agent tokens,
reading credential values back, a command-line interface for
administration, and others. The list, with the reasons, is in
[ADR 001](adr/001-scope-of-the-first-version.md).

## Components

```
                  +------------------------------ keystile server ---------------------------+
 agent process    |                                                                          |
 HTTPS_PROXY=...  |  proxy listener (:14322)                   API/UI listener (:14321)       |
 ---------------->|   CONNECT / absolute-form HTTP               Dream: Web API, Web UI       |
                  |   -> session check                           -> users, API tokens        |
                  |   -> TLS interception (CA)                                               |
                  |   -> service match, injection                                            |
                  |   -> upstream (TLS client)  ---------------------------------------> APIs |
                  |                                                                          |
                  |  core (pure): host patterns, service matching, substitution, policies    |
                  |  crypto: data key, credential encryption, tokens, password hashes        |
                  |  store: SQLite or PostgreSQL through caqti, migrations                   |
                  +--------------------------------------------------------------------------+
 browser / CLI / Terraform  ------------------------------------------------> API/UI listener
```

One process, `keystile server`, runs both listeners. The API and UI listen on
`127.0.0.1:14321` and the proxy on `127.0.0.1:14322` by default. Both
addresses can be changed, and the proxy can be turned off. Proxy URLs name
the proxy's address, with loopback for `0.0.0.0` and `::`, or the address
given with `--proxy-public-address`.

The OCaml code is split into libraries under `lib/`, so that the parts with
the rules can be tested without sockets or a database:

| Library | Contents |
|---|---|
| `keystile.core` | Types of the domain, host patterns and matching, substitution, the decision for a request. No I/O. |
| `keystile.crypto` | Key derivation, the data key, AES-GCM, tokens, password hashes. |
| `keystile.store` | Schema, migrations, queries. |
| `keystile.ca` | The CA, issuing and caching leaf certificates. |
| `keystile.proxy` | The proxy listener and the forwarding of requests. |
| `keystile.http_client` | keystile's own HTTP requests (to an OpenID Connect provider, to a token endpoint): HTTP/1.1 over ocaml-tls, with a check of the addresses it connects to. |
| `keystile.oidc` | Logging in with an OpenID Connect provider: discovery, keys, the checks of ID tokens. |
| `keystile.oauth` | Refreshing the access token of an OAuth credential at its token endpoint. |
| `keystile.web` | Web API and Web UI on Dream. |
| `keystile.server` | `keystile server`: starts both listeners and trims the request log and the record of changes. |
| `keystile` | The version. |
| `keystile.skills` | The agent skills in `skills/`, embedded for `keystile skills add`. |
| `keystile.catalog` | The service templates of `catalog/services.json`, embedded and checked as services. |
| `bin/` | The `keystile` command (cmdliner). With `--json`, each command prints its result or error as JSON ([cli.md](cli.md)). `keystile doctor` checks the agent's or the server's setup. |

## Data model

All IDs are random UUIDs (v4). Times are UTC, stored as RFC 3339 text of a
fixed width. Names (vault, service, agent) are slugs: 3 to 64 characters of `a-z`,
`0-9` and `-`, not starting or ending with `-`. Credential keys are
`UPPER_SNAKE_CASE`.

| Table | Columns | Notes |
|---|---|---|
| `schema_version` | `version` | Applied migrations. |
| `master_key` | `kdf`, `kdf_params`, `salt`, `wrapped_dek`, `created_at` | One row. The data key (DEK) wrapped by the key derived from the master password. |
| `ca` | `cert_pem`, `key_ciphertext`, `created_at` | One row. The CA key is encrypted with the DEK. |
| `users` | `id`, `email`, `password_hash`, `role`, `instance_role`, `created_at` | `instance_role`: `owner`, `member` or `no-access` (see [Users and roles](#users-and-roles)). `role` is always `owner` and not read. |
| `ui_sessions` | `id`, `user_id`, `token_hash`, `created_at`, `last_seen_at`, `expires_at` | Web UI logins (cookie). |
| `user_identities` | `id`, `user_id`, `issuer`, `subject`, `email`, `created_at`, `last_login_at` | Identities at the OpenID Connect provider, linked to users. Unique `(issuer, subject)`. `email` is as the provider gave it when linked. |
| `identity_link_urls` | `id`, `user_id`, `token_hash`, `created_by`, `created_at`, `expires_at` | One-time link URLs (see [OpenID Connect](#openid-connect)). |
| `oidc_flows` | `key_hash`, `ciphertext`, `expires_at` | OpenID Connect logins that wait for the provider, sealed with the DEK (see [OpenID Connect](#openid-connect)). |
| `api_tokens` | `id`, `user_id`, `name`, `token_hash`, `created_at`, `last_used_at`, `expires_at` | For the API, the CLI and Terraform. `expires_at` may be null. |
| `vaults` | `id`, `name`, `unmatched_host_policy`, `created_at`, `updated_at`, `proposals_enabled` | Policy: `deny` (default) or `passthrough`. `proposals_enabled` is on by default. |
| `vault_members` | `vault_id`, `user_id`, `role`, `created_by`, `created_at` | A user's role on a vault: `admin`, `member` or `proxy` (see [Users and roles](#users-and-roles)). The user who creates a vault becomes its admin. |
| `credentials` | `id`, `vault_id`, `key`, `kind`, `ciphertext`, `oauth_generation`, `created_at`, `updated_at` | Unique `(vault_id, key)`. `kind` is `static` or `oauth`; for `oauth`, `ciphertext` is the access token. `oauth_generation` keeps an OAuth credential's generation while it is static. |
| `oauth_credentials` | `credential_id`, `token_url`, `client_id`, `token_auth`, `client_secret`, `scopes`, `refresh_token`, `expires_at`, `generation`, `lease_until`, `stopped`, `last_refreshed_at`, `last_error`, `last_error_at`, `created_at`, `updated_at`, `authorize_url` | What refreshes an OAuth credential's access token. `client_secret` and `refresh_token` are encrypted with the DEK. `generation` goes up with each refresh, each failed one, and each time a user sets the credential, and does not go back when it was made static and then OAuth again. `lease_until` marks a refresh that runs (it does not raise `generation`), so that one server refreshes at a time. `last_error` is a short code, never what the token endpoint answered. Refreshing changes `ciphertext`, not `credentials.updated_at`. `authorize_url` is set for a credential that was connected. |
| `oauth_connect_flows` | `key_hash`, `user_id`, `ciphertext`, `expires_at` | OAuth credentials being connected, while the browser is at the provider, sealed with the DEK (see [OAuth credentials](#oauth-credentials)). |
| `services` | `id`, `vault_id`, `name`, `host`, `port`, `path_prefix`, `auth`, `substitutions`, `substitution_headers`, `substitution_query_params`, `enabled`, `created_at`, `updated_at` | `auth`, `substitutions`, `substitution_headers` and `substitution_query_params` are JSON. Unique `(vault_id, name)`, and unique `(vault_id, host, port, path_prefix)`, so that two services never have the same rule. |
| `service_credentials` | `service_id`, `vault_id`, `key` | The credentials each service uses. A foreign key to `credentials` with `ON DELETE RESTRICT` keeps a credential in use from being deleted. |
| `agents` | `id`, `name`, `description`, `created_at`, `updated_at` | |
| `agent_vaults` | `agent_id`, `vault_id`, `created_at` | Which vaults an agent may use. |
| `run_tokens` | `id`, `name`, `agent_id`, `vault_id`, `token_hash`, `created_by`, `created_at`, `last_used_at`, `expires_at` | For `keystile run`: they can only create the sessions of one agent on one vault (see [Run tokens](#run-tokens)). `expires_at` may be null. |
| `sessions` | `id`, `agent_id`, `vault_id`, `token_hash`, `created_by`, `created_at`, `expires_at`, `revoked_at`, `run_token_id`, `label` | Proxy sessions. `run_token_id` is the run token that created the session, if any. |
| `proposals` | `id`, `vault_id`, `agent_id`, `agent_name`, `session_id`, `session_label`, `status`, `services`, `credentials`, `message`, `created_at`, `expires_at`, `decided_by`, `decided_at`, `reason` | See [Proposals](#proposals). `services` and `credentials` (the slots) are JSON, without values. |
| `request_logs` | see [Request log](#request-log) | |
| `audit_events` | see [Record of changes](#record-of-changes) | No foreign keys: a record stays when what it names is deleted. |
| `settings` | `key`, `value` | Log retention and other instance settings. |

Deleting a vault deletes its credentials, services, grants, sessions and log
rows (foreign keys with `ON DELETE CASCADE`). Deleting an agent deletes its
grants, sessions and run tokens; its log rows keep the agent's name.
Removing an agent's access to a vault deletes the agent's run tokens for
that vault and revokes its active sessions there, in the same transaction.
Giving the access back does not bring them back. In the same way, removing
a user from a vault, or deleting the user, revokes the active sessions that
the user made there (with a run token of theirs or not) and deletes the run
tokens they made there. Grants, sessions and run
tokens refer to the agent and the vault by ID, so renaming either keeps them.
Removing an agent's access to a vault, or deleting the agent, also expires its
waiting proposals there.

### Services

A service has:

- `host`: an exact host (`api.example.com`) or a wildcard of one label
  (`*.example.com`, which matches `a.example.com` but not `example.com` or
  `a.b.example.com`). Hosts are compared in lower case. Names that are not
  ASCII are refused (there is no IDNA conversion). IPv4 addresses are
  allowed as exact hosts; IPv6 addresses are refused.
- `port`: optional. Without it, only HTTPS on port 443 matches, so that a
  credential never goes out in plain HTTP by accident. With it, that port
  matches in HTTPS and in plain HTTP.
- `path_prefix`: optional, such as `/api/`. It matches on whole bytes of the
  path before the query, after percent-decoding of unreserved characters
  only. Servers resolve `.` and `..` segments
  and often merge empty ones, so `/api/../admin` would match `/api/` but
  reach `/admin`. The proxy therefore refuses, with 400, any request whose
  path has a `.` or `..` segment (also when percent-encoded) or an empty
  segment (`//`), and a path prefix cannot have them either.
- `auth`, one of:
  - `{"type": "bearer", "token": "KEY"}` sets `Authorization: Bearer <value>`.
  - `{"type": "basic", "username": "KEY", "password": "KEY"}`; `password` is
    optional.
  - `{"type": "api_key", "key": "KEY", "header": "X-Api-Key", "prefix": ""}`.
  - `{"type": "headers", "headers": {"X-Api-Key": "{{ KEY }}"}}`: templates
    with `{{ KEY }}` references.
  - `{"type": "none"}`: no header is set. The service only allows the host,
    and may still use substitutions.
- `substitutions`: a list of `{"key": "KEY", "placeholder": "__stripe_key__",
  "in": ["header", "query", "body"]}`. `in` defaults to `["header"]`. A
  placeholder is at least 4 characters of RFC 3986
  unreserved characters, contains `__` or a character outside
  `[A-Za-z0-9_]`, and is matched literally. Placeholders are replaced in
  one pass from left to right: where two start at the same place, the longer
  wins, and a value that was put in is never searched for placeholders. In the body, the value is
  encoded for the content type: form bodies are percent-encoded, JSON bodies
  are escaped as JSON string content, other text bodies are replaced as is,
  and compressed or multipart bodies are left unchanged. `Content-Length` is
  updated. Bodies over a limit (1 MiB by default) are not substituted and the
  request is refused with 413, so that a placeholder never leaks upstream by
  accident.
- `substitution_headers`: the headers where placeholders are replaced,
  compared case-insensitively, for example `["Authorization"]`.
- `substitution_query_params`: the query parameters where placeholders are
  replaced, compared as sent (case-sensitively). A parameter ends at `&`.
  Some servers also split at `;`, so a parameter with a placeholder and a `;`
  is refused.
  A substitution with `header` or `query` in `in` (also when `in` is left
  out) needs some names in the matching list, or writing the service is
  refused with 422. Services stored before this check still load, and still
  turn off and on in the Web UI; writing one with the API or Terraform needs
  the names first.
- `enabled`.

The agent chooses where to put a placeholder, and an upstream may show back
what it received: a 404 with the path, a header echoed for debugging, a value
that can be written and read again. So placeholders are replaced only in the
headers and query parameters that the service names, never in the path, and
both lists are empty by default. A request with a placeholder anywhere else in
the path, the query or the headers is refused with 400
(`placeholder_not_allowed`), so that the placeholder does not reach the
upstream either. Bodies are not checked: a placeholder in a body is replaced
only when the substitution has `body` in `in`. The risk remains for the places
that are allowed: an upstream that returns the value of a named header or
parameter, or a body that can be read back, shows the credential to the
agent. Name only places that the upstream does not show back, and prefer the
auth types, which set the header themselves.

When several services match a request, the most specific wins: an exact host
before a wildcard, a set port before no port, then the longest path prefix.
Two services with the same host, port and path prefix are rejected when they
are saved, so the order never decides.

Matching considers disabled services too. When the most specific service is
disabled, the request is refused with 403; it does not fall back to a less
specific service. Disabling a service therefore never gives a request
another service's credential.

Every credential that a service references must exist in its vault when the
service is saved; otherwise the API answers 422. Deleting a credential that a
service references is refused with 409.

The header that a service sets replaces any header of the same name that the
agent sent. The agent can therefore send a dummy value, such as
`Authorization: Bearer dummy`, as many SDKs require.

**Catalog.** `catalog/services.json`, embedded in the binary, holds templates
of services that put a static key in a fixed header on one exact host, each
with `title` and the provider's document on authentication (`docs_url`)
([ADR 031](adr/031-a-small-built-in-service-catalog.md)). A template only
fills the service form, or a body for the Web API (`GET /api/v1/catalog`); it
creates nothing, and the service it makes is checked like any other. A test
checks that the Web API takes every template.

### Proposals

An agent whose request was refused can propose what it needs
([ADR 030](adr/030-agents-propose-and-people-approve-in-the-web-ui.md)).
When the vault takes proposals, the refusal and `GET /api/v1/session` have
`proposals_url`, an absolute URL built from `--public-url`, else the Web
API's address; an agent under `keystile run` proposes at
`$KEYSTILE_ENDPOINT/api/v1/session/proposals`, since the server cannot know
the address the agent reaches it at.
`POST /api/v1/session/proposals` with its session token takes `services`
(service bodies, as for the Web API), `credentials` (slots: `key`,
`description`, `obtain_url`, `obtain_instructions`) and `message`. A slot
takes no value (422); the person who approves enters it. Each service is
checked like any other, without `enabled` and the substitution fields, which
only a person sets (422), and without the rule of another service (409).
Every credential key it uses must exist in the vault or have a slot.
Services and slots that use an OAuth credential are refused. From these
errors an agent can learn the vault's key names and which are OAuth, never a
value: key names are not secret, and a proposal that sends an existing key
to a new place is what the approval page warns about.

A proposal waits for 24 hours, then is `expired`; at most 10 services and
10 slots each, 5 waiting per agent and 20 per vault (409 beyond). Only an
agent's session token may propose, on its own vault; an API token or a run
token gets 403. A vault member reads the vault's proposals with
`GET /api/v1/vaults/{vault}/proposals`; approving happens only in the Web
UI, and there are no approval tokens. A vault with `proposals_enabled` off
refuses proposals with 403; a vault managed with Terraform should turn it
off, since an approved proposal changes services outside the state.

**Approving.** A member of the vault opens the proposal on its Proposals tab.
The page shows each service next to the one of the same name, every setting
as a row (the auth's headers and keys, substitutions and Enabled too, so a
substitution that approving removes shows), with the host in ASCII and its
registrable domain in bold, and what the agent wrote (message, description,
where to get a key) in a frame of its own, as text, never as a link. A
service needs its box checked when it (a) sends an existing credential to a
destination that no service with it covers (the same host, the same port,
and a path inside the other's), (b) is more specific than another service
and takes over some of its requests, (c) moves a service to another host or
port, (d) has no credential in a `deny` vault, or (e) changes how a service
sends an existing credential: the kind of auth, a header name, the prefix
or a template (`lib/core/proposal_check.ml`). The person enters the value
of each slot there. The form carries a hash of the proposal's status, the
vault's policy and the times of its services and credentials; on approval,
one transaction checks the hash (the page is shown again if anything
changed), checks every service as when a person sends it, sets the
credentials, creates or replaces the services by name (a replaced service
stays enabled or disabled as it was), and marks the proposal approved.
Every record it writes carries `proposal_id`. A vault that stopped taking
proposals keeps those that wait: they can be rejected, not approved.
Rejecting keeps an optional reason of at most 500 characters, which the
agent can read.

## Proxy flow

The agent's environment, as `keystile run` sets it:

```
HTTPS_PROXY=http://<session token>:<vault>@127.0.0.1:14322
HTTP_PROXY=<same>
https_proxy, http_proxy=<same>
NO_PROXY, no_proxy=localhost,127.0.0.1,::1,<the Web API's host>
SSL_CERT_FILE, NIX_SSL_CERT_FILE, NODE_EXTRA_CA_CERTS, REQUESTS_CA_BUNDLE,
CURL_CA_BUNDLE, GIT_SSL_CAINFO, DENO_CERT=<path to the keystile CA certificate>
NODE_USE_ENV_PROXY=1
```

`NIX_SSL_CERT_FILE` is there because nixpkgs' OpenSSL reads it before
`SSL_CERT_FILE`.
The Web API's host, from `--endpoint`, skips the proxy because the agent
calls the Web API itself (`GET /api/v1/session`, proposals), and the proxy
would refuse it as a host that no service names; a service whose upstream is
that host, or for most clients one of its subdomains, on any port, gets its
requests directly, without credentials.
`keystile run` also passes `KEYSTILE_ENDPOINT`, and for an HTTPS Web API
`KEYSTILE_ENDPOINT_CA_FILE`: the trust it started with, which `keystile
doctor` uses only to call the Web API
([ADR 018](adr/018-pass-the-original-trust-to-doctor.md)).
The command line checks an HTTPS Web API's certificate with ocaml-tls
against the trust in [docs/cli.md](cli.md#an-https-web-api)
([ADR 019](adr/019-the-cli-calls-the-web-api-with-ocaml-tls.md)), and
against the host name, or the IP address when the endpoint gives one. Like the proxy
upstream, a host that is neither (a last label of digits only) is refused
with `unreachable` without connecting.

Clients send the user and password of the proxy URL as
`Proxy-Authorization: Basic base64(token:vault)`. keystile also accepts
`Proxy-Authorization: Bearer <token>`. The vault part is optional, since a
session belongs to one vault; when it is present, it must name that vault.

For HTTPS:

1. The client sends `CONNECT api.example.com:443`.
2. keystile reads the token from `Proxy-Authorization`, hashes it, and looks
   up a session that is not expired or revoked, whose agent still has access
   to the vault. Otherwise it answers `407`.
3. If no enabled service of the vault matches the host and port (whatever the
   path) and the vault's policy is `deny`, keystile answers `403` with a body
   that names the host and the vault, and logs the denial. No TLS
   interception happens.
4. keystile answers `200 Connection established`, and performs a TLS server
   handshake with a certificate for `api.example.com` that its CA signs. The
   certificate is issued on first use and cached in memory (ECDSA P-256 key,
   valid for 7 days, `subjectAltName` = the host). ALPN offers `http/1.1`
   only.
5. keystile reads HTTP/1.1 requests on the decrypted connection, one after
   another (keep-alive). A request has a body only when it has
   `Transfer-Encoding: chunked` or a `Content-Length` above 0, whatever its
   method; any other `Transfer-Encoding` or a `Content-Length` that is not
   a plain number answers 400. The `Host` header is set to the host and
   port of `CONNECT`. For each request:
   1. It matches the services of the vault against host, port and path. With
      no match, the policy decides: `deny` answers 403, `passthrough`
      forwards the request without credentials. A disabled service answers
      403.
   2. It decrypts the referenced credentials (with the DEK in memory), sets
      the header of the auth type, applies substitutions, and removes
      hop-by-hop headers and `Proxy-Authorization`. An OAuth credential's
      access token is refreshed first when it is about to expire
      ([OAuth credentials](#oauth-credentials)).
   3. It resolves the upstream host, refuses addresses in private, loopback,
      link-local and metadata ranges unless `--allow-private-upstream` lists
      them, and connects with TLS to an address that it allowed. It checks
      the resolved addresses, not the name, so a name that resolves to a
      refused address (DNS rebinding) is refused too. The upstream certificate is verified against the
      system trust store and the host name. A host that TLS cannot check
      as a name or an IP address (a last label of digits only) gets 502
      without connecting.
   4. It forwards the request and streams the response back. If the
      response is a WebSocket upgrade (`101`), it relays bytes in both
      directions from then on. keystile answers `Expect: 100-continue`
      itself and does not send `Expect` upstream; other informational
      responses from upstream (`100`, `103`) are dropped. The status lines
      and headers before the body, informational responses included, may
      take about 64 KiB (counted with what is read ahead); a longer head
      gets 502. In a body, a chunk's size line or the trailer, in either
      direction, must end within 128 KiB: else the agent's request gets
      400, and the upstream's response is cut off.
   5. It writes a row in the request log.
6. The session is checked again for each request, so a revoked or expired
   session stops working on open connections too. A WebSocket connection is
   the exception: once it is upgraded, keystile relays bytes without looking
   at them, so the connection stays open until either side closes it. New
   requests and connections on the session are refused.

For plain HTTP, the client sends an absolute-form request
(`GET http://api.example.com/x`) to the proxy, with `Proxy-Authorization` on
each request. keystile applies step 5 without TLS, with the `Host` header
set from the request target. Only services with a port match plain HTTP.
The hop from the agent to the proxy is plain HTTP in both cases, so the
proxy should listen on loopback or on a trusted network.

### OAuth credentials

An OAuth credential is a credential whose value is an access token, with a
refresh token and the token endpoint that renews it. Services use it as any
other credential ([ADR 027](adr/027-oauth-credentials-refreshed-when-used.md)).

- **Setting one**: a member of the vault gives the token URL (HTTPS), the
  client ID, how the client authenticates (`none`, `basic` or `post`, with a
  client secret for the last two), the scopes, and a refresh token: `oauth` in
  `PUT /api/v1/vaults/{vault}/credentials/{key}`, or the Web UI. keystile
  refreshes at once with them, and refuses the credential (422,
  `oauth_refresh_failed`) if that fails. The refresh token is asked for each
  time the credential is set, so that a new token URL never receives a
  secret stored for another one. Neither the tokens nor the client secret
  are returned: the list shows the client, the expiry, the last refresh and
  the last error. Setting one needs the `member` role on the vault, as any
  credential does, and is recorded without the secret or the tokens.
- **Connecting one** ([ADR 029](adr/029-connect-oauth-credentials-with-urls-the-owner-gives.md)):
  with `--public-url`, the Web UI also sends the user's browser to the
  provider's authorization URL, which the user gives with the token URL and
  the client; keystile has no list of providers. It goes with
  `response_type=code`, the scopes, a state and a PKCE challenge (S256);
  parameters already in the URL, such as `access_type=offline`, stay. The
  provider sends the browser back to `<public-url>/oauth/callback`, where
  keystile exchanges the code (`grant_type=authorization_code`, with the
  verifier) at the token endpoint, as a refresh is sent, and stores the
  credential as a pasted one, with its authorization URL, so that it can be
  connected again. A provider that gives no refresh token is refused. The
  flow waits up to 10 minutes in `oauth_connect_flows`, sealed with the DEK
  under the SHA-256 of a key in a cookie (`keystile_oauth_connect`,
  `SameSite=Lax`, since the provider sends the browser back from another
  site), and is deleted as it is taken, so that any server finishes it, once.
  It names the user who started it, since the `Strict` session cookie does
  not come back with the browser: starting needs the `member` role on the
  vault, the callback checks again that the user still has it, and the
  credential is recorded as set by that user. At most 10 wait for a user, and 20,000 in
  all; past either, the oldest is dropped. Only the provider's error code
  (one of RFC 6749, section 4.1.2.1, else `other`) is shown; its text, the
  code and the tokens are not logged.

- **When**: the proxy refreshes the access token when a request is about to
  use it and it expires in less than 5 minutes, or in less than half its
  lifetime (from `last_refreshed_at` to `expires_at`) when that is shorter,
  so that a token that lives 5 minutes is not refreshed at each request. An
  access token without a
  known expiry is never refreshed, and there is no refresh in the background
  or on an upstream's `401`: the request body may already be on its way.
- **One at a time**: requests of one server wait for one refresh. Servers
  take a lease in the database (`oauth_credentials.lease_until`, 60
  seconds) with an `UPDATE` at the generation they read; the one that gets
  it asks the endpoint, outside any transaction, and writes the new tokens
  at that generation, which then goes up. The others use the access token
  while it lasts, or wait up to 10 seconds for the new one. A write after
  a user set the credential again changes nothing.
- **The request**: `grant_type=refresh_token` (RFC 6749, section 6), with
  the client ID, the scopes if any, and the client secret in `Authorization:
  Basic` or in the form. HTTPS only, checked as upstreams are (the system
  trust store and the host name), to addresses that the upstream check
  allows (`--allow-private-upstream`). 10 seconds, at most 64 KiB, no
  `HTTP_PROXY`, no redirects.
- **Writing**: the new access token, and the new refresh token if the
  endpoint sent one (else the old one stays). `credentials.updated_at` does
  not change: it is when a user last set the credential, which Terraform
  compares.
- **Failures**: a `5xx`, `408` or `429`, a timeout or a failed connection may
  pass: the access token is used while it lasts, the endpoint is not asked
  again for 30 seconds, and only a request that has no usable access token
  gets `502`. Any other answer (`invalid_grant`, say, which often means the
  grant was revoked) stops the credential: every request from then on gets
  `502`, even while the access token lasts, until a member of the vault sets
  the credential again. The `502` is `credential_refresh_failed` ("credential
  KEY could not be refreshed"), and its log row has the decision `error` and
  the credential's key.
- **What is kept of an answer**: the status and one of the error codes of
  RFC 6749, section 5.2 (`other` for any other), in `last_error` and in the
  server's log. The body and `error_description` are dropped: an endpoint
  may echo a token there.
- **What is left**: an endpoint that rotates refresh tokens and answers, but
  whose answer keystile does not write (the server stops on the way),
  leaves the credential with a refresh token that no longer works. A member of
  the vault sets it again.

### Limits on connections

Both listeners answer before they know who is asking, so anyone who reaches
their ports can open connections. One process serves both, so connections held
open on one port could use up the file descriptors of the other too. Each
listener has its own limits, set with flags of `keystile server`.

The proxy:

- At most 100 connections at once (`--proxy-max-connections`). Further
  connections wait in the listen queue until one closes. Each connection uses
  two file descriptors, one to the agent and one upstream.
- At most 64 connections at once for one agent, across all of its sessions
  (`--proxy-max-connections-per-agent`), so that one agent cannot take every
  place. That is enough for a package manager's parallel downloads (uv opens
  50) and leaves 36 for other agents. One more is refused with 429 and
  `too_many_connections`, rather than kept waiting, since it would hold a place
  while it waits. A connection counts for the agent of its first request.
- 10 seconds to send the headers of the first request on a new connection,
  before the agent has shown a token (`--proxy-auth-timeout`). A connection
  that never authenticates gives its place back quickly.
- 60 seconds to send the next request's headers on a kept-alive connection,
  and to finish the TLS handshake inside a tunnel (`--proxy-header-timeout`).
  Then the connection is closed.
- 600 seconds for the upstream to send its response headers
  (`--proxy-response-timeout`). Then keystile answers 504 with
  `upstream_timeout`.

Bodies, event streams and WebSockets have no time limit: a long download or
stream is not cut off.

The Web API and UI:

- At most 32 connections at once (`--web-max-connections`), and as many again
  on the Unix socket of `--listen-socket`. Further ones wait in the listen
  queue.
- 30 seconds for each request to arrive and be answered, counted from when the
  connection opens or from the previous answer (`--web-request-timeout`). This
  covers slow headers, slow bodies and idle kept-alive connections. Then the
  connection is closed.

When a listener is full, or `accept` fails, a warning is logged the first
time and then at most once a minute. The file descriptors that the defaults
need are in [deployment.md](deployment.md#network).

Errors that keystile itself returns to the agent are JSON:
`{"error": "host_not_allowed", "message": "...", "host": "...", "vault": "..."}`,
with a header `X-Keystile-Error` that carries the code, so that an agent can
tell them from upstream errors. When the vault takes proposals,
`host_not_allowed` also has `proposals_url`, the absolute URL where an agent
can propose a service ([Proposals](#proposals)); it is built from
`--public-url`, else the Web API's address, with `0.0.0.0` turned into
`127.0.0.1` ([containers](deployment.md#containers)). An agent under
`keystile run` takes it only as a sign that the vault takes proposals, and
sends them to `KEYSTILE_ENDPOINT`.

## Encryption and keys

- **Data key (DEK)**: 256 random bits, created by `keystile init`. Every
  secret at rest is encrypted with it: credential values, the refresh
  tokens and client secrets of OAuth credentials, the OAuth credentials
  being connected, and the CA key.
  `init` writes the wrapped key only if there is none, in one statement, and
  then creates the CA and the owner: of inits run at once on one database,
  one does, and the others stop as already initialized.
- **Key encryption key (KEK)**: derived from the master password with a
  memory-hard function, scrypt (see [ADR 010](adr/010-scrypt-and-mirage-crypto.md)), and a random
  128-bit salt. It wraps the DEK. It is never stored.
- **Cipher**: AES-256-GCM with a random 96-bit nonce for each encryption.
  The stored value is `version || nonce || ciphertext || tag`. The
  associated data binds a ciphertext to its place, such as
  `keystile:credential:<vault id>:<key>` (`keystile:oauth-refresh:...` and
  `keystile:oauth-client-secret:...` for an OAuth credential's refresh token
  and client secret), so that a value copied to another row or column does
  not decrypt.
- **Data directory**: the database lives in `keystile.db` in a directory
  given by `--data-dir` or `KEYSTILE_DATA_DIR`, by default
  `$XDG_DATA_HOME/keystile` or `~/.local/share/keystile`, created with mode
  0700. With PostgreSQL, the database is in a URL instead
  ([Storage](#storage)), and there is no data directory. The master password and the passwords of users have at least 12
  characters.
- **Start**: `keystile server` reads the master password from
  `KEYSTILE_MASTER_PASSWORD` (then removes it from the environment), from a
  file given by `--master-password-file`, from stdin with `--password-stdin`,
  or from a prompt. It derives the KEK, unwraps the DEK and keeps only the
  DEK in memory. A wrong password stops the server.
- **Change**: changing the master password wraps the DEK again. Credentials
  are not re-encrypted. The server reads the master password only when it
  starts (see [deployment.md](deployment.md#giving-the-server-the-master-password)).
  There is no command to rotate the DEK itself.
- **Tokens** (UI sessions, API tokens, run tokens, proxy sessions): 256
  random bits, encoded in base64url with a prefix (`ks_ui_`, `ks_api_`,
  `ks_run_`, `ks_sess_`) so
  that secret scanners can find them. Only their SHA-256 hash is stored. The
  raw token is shown once.
- **User passwords**: hashed with the same function as the KEK, with a salt
  per user and the parameters stored next to the hash so that they can be
  raised later. Compared in constant time.
- **Memory**: secrets are OCaml strings; the garbage collector can copy them,
  so keystile does not promise to wipe them from memory.

## Authentication and permissions

### Users and roles

Each user has a role on the instance
([ADR 025](adr/025-roles-per-instance-and-per-vault.md)), checked on every
request, for API tokens and the Web UI alike:

| Role | Can |
|---|---|
| `owner` | Users and their roles, link URLs, settings, the master password. Every vault's name and members, deleting any vault, and adding anyone to a vault, itself included. Every agent. |
| `member` | Creating vaults and agents; the agents whose vaults it is a member or an admin of all (an agent without access too): seeing, renaming and deleting them. |
| `no-access` | Its own password, API tokens and linked accounts. |

Every user sees the vaults it is a member of. Inside a vault, the role there
counts (`vault_members`):

| Role on a vault | Can |
|---|---|
| `proxy` | See its services, credential keys and types (a value or OAuth, without the OAuth client or state), which agents have access, its members and its request log. Create sessions and run tokens for the agents that have access, and revoke its own. |
| `member` | Also see the client and state of OAuth credentials, set and delete credentials, change services and which agents have access, and revoke anyone's sessions and run tokens there. |
| `admin` | Also add, change and remove members, rename the vault, change its policy, and delete it. |

An owner sees what is inside a vault only as its member, like anyone else:
it adds itself (joins) with `PUT /api/v1/vaults/{vault}/members/{user}`, or
the Join button of the UI. A vault with no admin is fixed by an owner.

`keystile init` creates the first owner. A user created with the Web API
without a role has `no-access`. The last owner cannot be deleted or given
another role. A route that the role does not allow answers 403, and the UI
leaves out its links and buttons. A vault that the user is not a member of
answers 404, as one that does not exist, except on the routes that let
owners in; in the UI, an owner gets a page to join it. The vault's creator
becomes its admin. A database from before roles starts with no members, and
its owners join the vaults they need. After an upgrade, the owner who made a
run token joins the vault it is for: until then, the token's new sessions are
refused with 403. Sessions made before the upgrade last until they expire.

Removing a user from a vault, or deleting the user, revokes the active
sessions and run tokens that the user made there, as removing an agent's
access does (see [Data model](#data-model)): what someone made on a vault
does not outlive their place in it. Creating a session or a run token checks,
in the same transaction, that the user it is made for is a member of the
vault, so that one made as the user leaves is refused (403). Changing a role
within the vault, or on the instance, revokes nothing.

Agents are not users. They cannot log in and cannot call the management API.
With a session token, an agent can only use the proxy and call
`GET /api/v1/session`, which describes its session (see below). With a run
token, it can only create and revoke sessions of its own agent on its own
vault (see [Run tokens](#run-tokens)).

### Ways to authenticate

| Who | How | Where |
|---|---|---|
| User in a browser | Email and password, or the OpenID Connect provider (see [OpenID Connect](#openid-connect)), then a cookie (`HttpOnly`, `Secure` when served over HTTPS, `SameSite=Strict`) that holds a UI session token. UI sessions expire after 12 hours of inactivity and 30 days in total. | Web UI |
| User with the CLI or Terraform | `Authorization: Bearer ks_api_...` | Web API |
| `keystile run` | `Authorization: Bearer ks_run_...` | `POST /api/v1/sessions` for its agent and vault, `DELETE /api/v1/sessions/{id}` for the sessions it created; 403 everywhere else |
| Agent | `Proxy-Authorization` with a session token | Proxy, and `GET /api/v1/session` |

Every POST from the UI carries a CSRF token derived from the UI session token
(a hash of it with a fixed label), as a hidden form field or as the
`X-CSRF-Token` header that htmx sends. Dream's `Dream.csrf_tag` is not used,
since it ties the token to Dream's own sessions, which keystile does not have.
Login attempts (and passwords given to `POST /api/v1/tokens`) are limited
within 15 minutes: 5 failures for an email from one address, 20 for an email
from any address, and 100 from one address across emails. An IPv6 address
counts as its /64, which one host usually has whole. The address is the
connection's, unless the connection comes from a range given with
`--trusted-proxy`: then `X-Forwarded-For` is read from the right, past the
addresses in those ranges, and the first other one is the client's
([ADR 022](adr/022-trust-x-forwarded-for-only-from-named-proxies.md)). A
missing header, or an entry read before the client's that is not an address,
leaves the connection's address. A request on the Unix socket of
`--listen-socket` (mode 0660, in a directory that only keystile or root can
write to) is read the same way without `--trusted-proxy`, and is counted as
`unix` when the header gives no address
([ADR 023](adr/023-serve-the-web-api-on-a-unix-socket.md)). The server's log
shows the same address. An attempt counts as failed from the moment it starts
until it succeeds, so that attempts sent at the same time cannot all get
through. At most two password checks (scrypt) run at once, in threads, so that
logins do not stop the proxy.
Request bodies are refused with 413 before they are read when they are larger
than 1 MiB under `/api/`, or 64 KiB for the forms of the Web UI.

### OpenID Connect

With `--oidc-issuer`, users can also log in with one OpenID Connect
provider; the reasons are in [ADR 013](adr/013-log-in-with-openid-connect.md),
and the setup in [deployment.md](deployment.md#log-in-with-an-openid-connect-provider).

- `/oidc/login` starts the authorization code flow with PKCE (S256), a state
  and a nonce, kept for 10 minutes and used once; a cookie
  (`keystile_oidc`, `SameSite=Lax`, since the provider sends the browser back
  from another site) ties the flow to the browser. The flow is kept in the
  database (`oidc_flows`), sealed with the DEK under the SHA-256 of the
  cookie's value, so that any server on the database finishes it; taking it
  deletes it, so only one does. At most 20,000 flows wait at once; the oldest
  are dropped. Since `/oidc/login` needs no login, keeping a flow does not
  take the lock of the servers' writes: it removes the expired flows, then
  the oldest when the table is full, then adds its own, each statement
  committed on its own; when removing fails, it only warns.
- `/oidc/callback` checks the state, exchanges the code, and checks the ID
  token: RS256 or ES256 only, `iss`, `aud`, `azp`, `exp`, `iat` (at most 10
  minutes old) and `nonce`, with 60 seconds of leeway. Access and refresh
  tokens are dropped. It answers with a page that moves on to `/vaults`, since
  a `Strict` cookie set there would not come with a redirect.
- Only an identity (issuer and subject) linked to a user logs in; users are
  never created, and never matched by email. A user links one from the
  account page, or an owner gives them a link URL,
  `<public-url>/oidc/link#<code>`, that works once for 24 hours and logs them
  in. The code is after `#` so that it stays out of the request log.
  Unlinking ends the user's UI sessions.
- The discovery document is fetched at start, and again at a login if that
  failed, at most every 10 seconds. The keys are fetched again for an unknown
  key, at most every 5 minutes. Only HTTPS, or HTTP to loopback.
- Logging out ends keystile's session only. Logins, refusals and links are
  logged, without codes or tokens. The Web listener logs each request by its
  method and path, without the query, so that the code and the state sent
  back to `/oidc/callback` and `/oauth/callback` stay out of the logs.

`--no-password-login` refuses the login form and HTTP Basic for
`POST /api/v1/tokens`; API tokens keep working. It applies to every user,
owners too. Restarting without it lets users in with their passwords again.

### Sessions

A session ties an agent to a vault for a duration between 5 minutes and 7
days (24 hours by default). A member of the vault creates one in the UI or with
`POST /api/v1/sessions`; `keystile run -- <cmd>` creates one with the run
token in `KEYSTILE_TOKEN`, runs the command with the proxy environment, and
revokes the session when the command exits, or when keystile fails before
starting it (the CA cannot be fetched or written), or gets `SIGHUP`,
`SIGTERM`, `SIGINT` or `SIGQUIT` before starting it; then it exits with 128
plus the signal number. Once the command runs, if keystile itself gets
`SIGHUP` (the terminal closed) or `SIGTERM`, it passes the signal to the
command and still waits for it before revoking the session; `SIGINT` and
`SIGQUIT` from the terminal reach the command directly. It exits with the
command's status, or 128 plus the signal number if a signal ended the
command. `keystile run --print-env`
prints the environment as shell exports instead, for tools that start the
agent themselves; that session lasts until it expires or is revoked. Both
also set `KEYSTILE_ENDPOINT`, the Web API's address without a user name or
password, for `GET /api/v1/session` and `keystile doctor`. An
agent has at most 10 active sessions by default (`--max-sessions-per-agent`),
across its vaults; one more is refused with 409. Lowering it does not revoke
sessions that already exist.

A session may have a label, such as the ID of the job that runs the agent:
`label` in `POST /api/v1/sessions`, or `keystile run --label`. It is 1 to 64
characters of `A-Z`, `a-z`, `0-9` and `-_.:/@=`, and cannot be changed. The
session list, `GET /api/v1/session` and each row of the
[request log](#request-log) show it, and the log can be filtered by it, so
that the rows of one job can be found. Labels are shown in plain text: do not
put a secret in one. A label is whatever the creator chose; it is not unique or
checked, so the agent and session of each row say whose it is.

### Run tokens

`keystile run` removes `KEYSTILE_TOKEN` from the command's environment, but
the command runs as the same OS user and can still read the environment that
`keystile run` started with (`/proc/<pid>/environ`, `ps -E` on macOS), the
shell that started it, and that shell's history. So whatever token
`keystile run` holds, the agent can hold too. A user's API token there
would let the agent create a service that points at its own host and send
the vault's credentials to it.

`keystile run` therefore takes only a run token (`ks_run_...`), and refuses
an API token. A member of the vault creates a run token for an agent and the vault
on the agent's page of the UI, with `POST /api/v1/run-tokens`, or with
`keystile run-token create`; it can expire or not. A run token can create
sessions of that agent on that vault (`POST /api/v1/sessions`, where `agent`
and `vault` may be left out), and revoke the sessions it created. Every other
route answers 403.

If a run token leaks, the holder can create sessions of that agent on that
vault, which is what the agent could already do with its session. Revoking a
session does not stop an agent that holds the run token, since it can create
another. To stop it, revoke the run token: that also revokes the active
sessions it created. Removing the agent's access to the vault revokes all its
run tokens and sessions there.

`keystile run` is for agents that run as the OS user of the person who
starts them, such as a coding agent on a laptop. An agent under another OS
user gets only a run token, or only the output of `keystile run --print-env`,
never that person's API token; the steps are in
[deployment.md](deployment.md#keep-agents-apart-from-the-server).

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
`lib/web/api.ml` (see [Users and roles](#users-and-roles)): a role on the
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
| `POST /api/v1/session/proposals`; `GET /api/v1/session/proposals/{id}` | For an agent's session token: propose services and credential slots, and read one's own proposal ([Proposals](#proposals)). |
| `GET /api/v1/catalog` | The service templates ([Catalog](#services)), for any user's API token or an agent's session token; a run token gets 403. |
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
| Vault | Tabs: Services (list, create, edit, enable, disable, delete), Credentials (keys, set, delete; values cannot be read; OAuth credentials pasted or connected through the provider), Access (which agents have access, add, remove), Log (filters, newer rows loaded with htmx), Members (add, change the role, remove), Proposals (for members: the list, and a proposal's page to approve or reject it, see [Proposals](#proposals)), Activity (the vault's record of changes, for admins), Vault settings (unmatched host policy, proposals, rename, delete). |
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
each. See [deployment.md](deployment.md#several-servers).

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
`%XX` escaping of the [request log](#request-log), for rows written before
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
| `keystile_vault` | `name`, `unmatched_host_policy`, `proposals_enabled` (true by default, as on the server; false is advised, see [Proposals](#proposals)). |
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
