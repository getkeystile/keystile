---
title: Authentication and permissions
---

## Users and roles

Each user has a role on the instance
([ADR 025](https://github.com/getkeystile/keystile/blob/main/docs/adr/025-roles-per-instance-and-per-vault.md)), checked on every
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
access does (see [Data model](/keystile/how-it-works/data-model/)): what someone made on a vault
does not outlive their place in it. Creating a session or a run token checks,
in the same transaction, that the user it is made for is a member of the
vault, so that one made as the user leaves is refused (403). Changing a role
within the vault, or on the instance, revokes nothing.

Agents are not users. They cannot log in and cannot call the management API.
With a session token, an agent can only use the proxy and call
`GET /api/v1/session`, which describes its session (see below). With a run
token, it can only create and revoke sessions of its own agent on its own
vault (see [Run tokens](/keystile/how-it-works/authentication/#run-tokens)).

## Ways to authenticate

| Who | How | Where |
|---|---|---|
| User in a browser | Email and password, or the OpenID Connect provider (see [OpenID Connect](/keystile/how-it-works/authentication/#openid-connect)), then a cookie (`HttpOnly`, `Secure` when served over HTTPS, `SameSite=Strict`) that holds a UI session token. UI sessions expire after 12 hours of inactivity and 30 days in total. | Web UI |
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
([ADR 022](https://github.com/getkeystile/keystile/blob/main/docs/adr/022-trust-x-forwarded-for-only-from-named-proxies.md)). A
missing header, or an entry read before the client's that is not an address,
leaves the connection's address. A request on the Unix socket of
`--listen-socket` (mode 0660, in a directory that only keystile or root can
write to) is read the same way without `--trusted-proxy`, and is counted as
`unix` when the header gives no address
([ADR 023](https://github.com/getkeystile/keystile/blob/main/docs/adr/023-serve-the-web-api-on-a-unix-socket.md)). The server's log
shows the same address. An attempt counts as failed from the moment it starts
until it succeeds, so that attempts sent at the same time cannot all get
through. At most two password checks (scrypt) run at once, in threads, so that
logins do not stop the proxy.
Request bodies are refused with 413 before they are read when they are larger
than 1 MiB under `/api/`, or 64 KiB for the forms of the Web UI.

## OpenID Connect

With `--oidc-issuer`, users can also log in with one OpenID Connect
provider; the reasons are in [ADR 013](https://github.com/getkeystile/keystile/blob/main/docs/adr/013-log-in-with-openid-connect.md),
and the setup in [Log in with an OpenID Connect provider](/keystile/deploy/openid-connect/).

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

## Sessions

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
[request log](/keystile/how-it-works/request-log/) show it, and the log can be filtered by it, so
that the rows of one job can be found. Labels are shown in plain text: do not
put a secret in one. A label is whatever the creator chose; it is not unique or
checked, so the agent and session of each row say whose it is.

## Run tokens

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
[Keep agents apart from the server](/keystile/deploy/keep-agents-apart/).
