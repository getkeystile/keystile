---
title: Authentication and permissions
---

People log in as users, and each user has roles that say what they can do.
Agents are not users: they reach keystile only with a session token, a
run token under `keystile run`, or an agent token. This page explains them,
and what revokes them.

## Users and roles

Each user has a role on the instance, and a role on each vault they are in.
keystile checks the roles on every request, for API tokens and the Web UI
alike. A change is checked again when it is saved, and refused if the user's
role no longer allows it, or if the token, UI session or password it came
with is no longer valid. See
[ADR 052](https://github.com/getkeystile/keystile/blob/main/docs/adr/052-check-access-again-when-saving.md).

The role on the instance:

| Role | Can |
|---|---|
| `owner` | Everything `member` can. Also manage users, their roles and their link URLs. Change the settings and the master password. See every vault's name and members, delete any vault, and add anyone to a vault, themselves included. Manage every agent, and its [agent tokens](#agent-tokens). |
| `member` | Create vaults and agents. Manage some agents (below). |
| `no-access` | Change their own password, API tokens and linked accounts. |

A `member` manages an agent (sees, renames and deletes it) when they have
the `member` or `admin` role on every vault that the agent has access to.
An agent with no access yet can be managed by any `member`. So renaming or
deleting an agent never touches a vault that someone else runs.

Every user sees the vaults they are in. Inside a vault, the role on that
vault counts:

| Role on a vault | Can |
|---|---|
| `proxy` | See the vault's services, credential keys and types, which agents have access, its members and its request log. Create sessions and run tokens for the agents that have access, and revoke their own. |
| `member` | Everything `proxy` can. Also see the client and state of OAuth credentials, set and delete credentials, change services and which agents have access, and revoke anyone's sessions and run tokens there. |
| `admin` | Everything `member` can. Also add, change and remove members, rename the vault, change its policy, and delete it. |

The `proxy` role sees whether a credential is a value or OAuth, but not the
OAuth client or its state. Nobody can read a credential's value.

An owner sees inside a vault only as one of its members, like anyone else.
They join it with `PUT /api/v1/vaults/{vault}/members/{user}`, or with the
**Join** button of the Web UI. An owner also fixes a vault that has no admin.

Some rules apply to every user:

- `keystile init` creates the first owner.
- A user created with the Web API without a role has `no-access`, as one
  created at their first [OpenID Connect](#creating-users-at-their-first-login)
  login.
- The last owner cannot be deleted or given another role.
- The user who creates a vault becomes its admin.
- A route that the role does not allow answers 403, and the Web UI leaves
  out its links and buttons.
- A vault that the user is not in answers 404, as one that does not exist.
  The routes that let owners in are the exception. In the Web UI, an owner
  gets a page to join the vault.

Agents cannot log in. With a session token, an agent can only use the proxy
and these routes of the Web API:

- `GET /api/v1/session`, which describes its session.
- `GET /api/v1/catalog`, the [service templates](/keystile/how-it-works/services/#service-templates).
- `POST /api/v1/session/proposals` and `GET /api/v1/session/proposals/{id}`,
  to send a [proposal](/keystile/how-it-works/proposals/) and to read its own.

A run token can only create and revoke sessions of its own agent on its own
vault (see [Run tokens](#run-tokens)).

## Ways to authenticate

| Who | How | Where |
|---|---|---|
| User in a browser | Email and password, or the [OpenID Connect](#openid-connect) provider. Then a cookie that holds a UI session token. | Web UI |
| User with the CLI or Terraform | `Authorization: Bearer ks_api_...` | Web API |
| `keystile run` | `Authorization: Bearer ks_run_...` | `POST /api/v1/sessions` for its agent and vault, and `DELETE /api/v1/sessions/{id}` for the sessions it created. |
| Agent | A session token: in `Proxy-Authorization` for the proxy, and as `Authorization: Bearer ks_sess_...` for the Web API | Proxy, and the routes of the Web API above |
| Agent that runs as a service | `Proxy-Authorization` with an agent token and a vault | Proxy only |

The UI session's cookie is `HttpOnly` and `SameSite=Strict`, and `Secure`
with `--secure-cookies`, for a TLS reverse proxy. A UI session ends after 12 hours without
use, and after 30 days in any case.

### CSRF

Every POST from the Web UI carries a CSRF token, as a hidden form field or
as the `X-CSRF-Token` header that htmx sends. The token is a hash of the UI
session token with a fixed label. keystile does not use Dream's
`Dream.csrf_tag`, because it ties the token to Dream's own sessions, which
keystile does not have.

### Changing a password

Changing your password ends your other Web UI sessions and the unused link URLs
you created. Tokens of every kind, agents' sessions and linked accounts keep
working, also those that someone else made with your password.

If someone else knew it, open your **Account** page, revoke the API tokens you
do not recognize, and unlink the accounts that are not yours. Other tokens and
changes made under your email are on the **Audit** page (for owners) and a
vault's **Activity** tab (for its admins). If a service was pointed at a host you
do not know, its credentials may have been sent there, so replace them.

### Forgotten passwords

An owner cannot set a new password for a user. With OpenID Connect, the user
can log in at the provider instead. If their account there is not linked yet,
send them a [link URL](#linking-an-identity).

Without a provider, delete the user, add them again, and put them back in
their vaults. The tokens and sessions they created stop working.

The last owner cannot be deleted. If that is you, first make a second owner,
with an API token you still have (`POST /api/v1/users`) or in the Web UI after
logging in at a provider that can
[confirm actions](#confirming-an-action-at-the-provider). If you can do
neither, start over with `keystile init` and a new database, and store the
credentials again.

### Limits on login attempts

keystile limits failed logins within 15 minutes. The same limits, with
the same counts, apply to the password given to `POST /api/v1/tokens` or
`PUT /api/v1/me/password`, and to the user's own password when the Web UI
asks for it again. The current master password, given to the Web UI or to
`PUT /api/v1/master-password`, has the same limits; only the count per
address is shared with logins.

| Counted per | Failures allowed in 15 minutes |
|---|---|
| One email from one address | 5 |
| One email from any address | 20 |
| One address, across emails | 100 |

An IPv6 address counts as its /64, because one host usually has the whole
/64. An attempt counts as failed from the moment it starts until it
succeeds, so attempts sent at the same time cannot all get through. A
successful password login sets the counts for that email and address back to 0.
A refused login is not in the
[record of changes](/keystile/how-it-works/record-of-changes/).

Each server counts on its own, in memory. With several servers, an address
gets these tries at each server, and a restart forgets them.

One user's password is checked or hashed (scrypt) at a time, in a thread
beside the proxy, which keeps answering meanwhile. The others wait their
turn. The proxy waits while the master password is changed. See
[ADR 051](https://github.com/getkeystile/keystile/blob/main/docs/adr/051-compute-scrypt-with-openssl-one-at-a-time.md).

### The client's address

The address that the limits count is the connection's. When the connection
comes from a range given with `--trusted-proxy`, keystile reads
`X-Forwarded-For` from the right, skips the addresses in those ranges, and
takes the first other one as the client's. A missing header, or an entry
before the client's that is not an address, leaves the connection's address.
See [ADR 022](https://github.com/getkeystile/keystile/blob/main/docs/adr/022-trust-x-forwarded-for-only-from-named-proxies.md).

A request on the Unix socket of `--listen-socket` is read the same way,
without `--trusted-proxy`. It counts as `unix` when the header gives no
address. See
[ADR 023](https://github.com/getkeystile/keystile/blob/main/docs/adr/023-serve-the-web-api-on-a-unix-socket.md).
The server's log shows the same address.

To set up a reverse proxy or the socket, see
[Network](/keystile/deploy/network/).

## OpenID Connect

With `--oidc-issuer`, users can also log in with one OpenID Connect
provider. To set it up, see
[Log in with an OpenID Connect provider](/keystile/deploy/openid-connect/).
For the reasons, see
[ADR 013](https://github.com/getkeystile/keystile/blob/main/docs/adr/013-log-in-with-openid-connect.md).

### Logging in

1. `/oidc/login` starts the authorization code flow, with PKCE (S256), a
   state and a nonce. A cookie with `SameSite=Lax` ties the flow to the
   browser. `Lax` is needed because the provider sends the browser back
   from another site.
2. keystile keeps the flow in the database for 10 minutes, encrypted with
   the data key. Any server on the database can finish it, and taking it
   deletes it, so only one does.
3. `/oidc/callback` checks the state, exchanges the code, and checks the ID
   token.
4. keystile answers with a page that moves on to `/vaults`. A redirect would
   not do, because a `Strict` cookie set there would not come with it.

Anyone can start a login, so storing a flow does not wait for other writes.
At most 20,000 flows wait at once, and the oldest are dropped first.

### The ID token

keystile accepts RS256 or ES256 only. It checks `iss`, `aud`, `azp`, `exp`,
`iat` and `nonce`, with 60 seconds of leeway. `iat` may be at most 10
minutes old. keystile drops the access and refresh tokens that come with the
ID token.

The discovery document is fetched at start, and again at a login if that
failed, at most every 10 seconds. The keys are fetched again for an unknown
key, at most every 5 minutes. The provider must use HTTPS, or HTTP to
loopback.

### Confirming an action at the provider

A user can [confirm a sensitive action](/keystile/how-it-works/web-ui/#confirming-it-is-you)
by logging in at the provider again, if their account is linked there.
`/reauth/oidc` starts a flow as for a login, with the waiting action in it,
and asks the provider with `prompt=login` and `max_age=0` to authenticate
the user again. At `/oidc/callback`, keystile checks the ID token as above,
and then that:

- the identity is linked to the user who sent the action;
- the ID token has `auth_time`, no earlier than when the browser left for
  the provider (with the leeway);
- the action has waited less than 5 minutes.

Otherwise nothing is done, the page says why, and the failure is recorded
as `user.reauth_fail`. A provider that leaves out `auth_time` cannot confirm
actions: OpenID Connect requires it when `max_age` is asked for, and
keystile does not fall back to `iat`. Its users confirm with their password
instead. With `--no-password-login`, restart the server for a while without
it, and let a user with a password do the action.

The callback does not do the action, and the UI session's `Strict` cookie
does not come back from the provider anyway. It answers with a page that
shows the action and a button. The key of the confirmed action is only in
that page, never in a cookie. The button sends a POST to `/reauth/finish`
from the Web UI's own origin, with the UI session's cookie again, and the
action is done once, for the same UI session.

### Linking an identity

Only an identity (issuer and subject) that is linked to a user logs in.
keystile never matches users by email, and creates them only as below.

A user links an identity from the account page, and stays logged in there
until the provider sends the browser back. An owner can also give a
user a link URL, `<public-url>/oidc/link#<code>`. It works once, for 24
hours, and logs the user in. Until the link URL is used, every owner sees on
the user's page who created it and when it expires, and can revoke it there
or in the Web API. It also stops working when the owner who created it
changes their password, revokes an API token, has an identity unlinked, is
deleted or is no longer an owner. The code comes after `#` so that it stays
out of the request log. Unlinking ends the user's UI sessions and the unused
link URLs they created.

### Creating users at their first login

With `--oidc-create-users` and `--oidc-create-users-claim NAME=VALUE`, a
login whose identity is linked to no user creates one, if the ID token has
the claim. For the reasons, see
[ADR 045](https://github.com/getkeystile/keystile/blob/main/docs/adr/045-create-users-at-their-first-openid-connect-login.md).

- The top-level claim `NAME` must be the string `VALUE`, or an array of
  strings with `VALUE` in it. Both compare byte for byte, with case. A
  missing, `null`, empty, number, boolean or object claim creates no user.
  `NAME` is printable ASCII without spaces; `VALUE` is UTF-8 without control
  characters, and may have spaces. Each is at most 255 bytes.
- The ID token's `email` becomes the user's email. It must be ASCII, at
  most 254 bytes, of the form `local@domain.tld`, without spaces, quotes or
  control characters, and `email_verified` must not be `false`. An ID token
  without `email_verified` creates a user too.
- An email that another user has is refused. It is not linked to that user.
- The user gets `no-access` and a random password that nobody knows. No
  claim gives a role.
- Creating the user and linking the identity are one write transaction.
  Logins of the same identity at once, on any number of servers, make one
  user.
- The record of changes has `user.create`, with `via: oidc` and the issuer,
  and `identity.link`, by the new user, then `user.log_in`.

A refused creation is logged with its reason, and records nothing.

### Logging out, and the logs

Logging out ends keystile's UI session only, not the one at the provider.

Logins, refusals and links are logged, without codes or tokens. The Web
listener logs each request by its method and path, without the query. So
the code and the state sent back to `/oidc/callback` and `/oauth/callback`
stay out of the logs.

`--no-password-login` refuses the login form, and HTTP Basic for
`POST /api/v1/tokens`. See
[Log in with an OpenID Connect provider](/keystile/deploy/openid-connect/).

## Sessions

A session ties an agent to a vault for 5 minutes to 7 days, 24 hours by
default. Anyone in the vault creates one in the Web UI, or with
`POST /api/v1/sessions`.

An agent has at most 10 active sessions, across its vaults
(`--max-sessions-per-agent`). One more is refused with 409. Lowering the
limit does not revoke sessions that already exist.

`keystile run -- <cmd>` creates a session with the run token in
`KEYSTILE_TOKEN`, runs the command with the proxy environment, and revokes
the session when the command exits. `keystile run --print-env` prints the
environment as shell exports instead, for tools that start the agent
themselves. That session lasts until it expires or is revoked. Both set
`KEYSTILE_ENDPOINT`, the Web API's address, for `GET /api/v1/session` and
`keystile doctor`. For signals and exit codes, see
[Command line](/keystile/reference/cli/#keystile-run).

A session may have a label, such as the ID of the job that runs the agent.
Set it with `label` in `POST /api/v1/sessions`, or `keystile run --label`.
A label is 1 to 64 characters of `A-Z`, `a-z`, `0-9` and `-_.:/@=`, and
cannot be changed. The session list, `GET /api/v1/session` and each row of
the [request log](/keystile/how-it-works/request-log/) show it, and the log
can be filtered by it.

Labels are shown in plain text, so do not put a secret in one. A label is
whatever its creator chose, and it is neither unique nor checked. The agent
and the session of a log row say whose the row is.

## Run tokens

`keystile run` removes `KEYSTILE_TOKEN` from the command's environment. But
the command runs as the same OS user, and can still read:

- the environment that `keystile run` started with (`/proc/<pid>/environ`,
  or `ps -E` on macOS),
- the shell that started it,
- that shell's history.

So whatever token `keystile run` holds, the agent can hold too. With a
user's API token, the agent could create a service that points at its own
host, and send the vault's credentials there.

`keystile run` therefore takes only a run token (`ks_run_...`), and refuses
an API token. A run token can create sessions of one agent on one vault, and
revoke the sessions it created. The other routes that take an API token
answer 403. In `POST /api/v1/sessions`, it may leave out `agent` and `vault`.

Anyone in the vault creates a run token for an agent that has access: on
the agent's page of the Web UI, with `POST /api/v1/run-tokens`, or with
`keystile run-token create`. A run token may have an expiry, or none.

If a run token leaks, the holder can create sessions of that agent on that
vault. The agent could already do that with its session. Revoking a session
does not stop an agent that holds the run token, because it can create
another. To stop it, revoke the run token. That also revokes the active
sessions it created.

`keystile run` is for agents that run as the OS user of the person who
starts them, such as a coding agent on a laptop. An agent under another OS
user gets only a run token, or only the output of
`keystile run --print-env`, never that person's API token. See
[Keep agents apart from the server](/keystile/deploy/keep-agents-apart/).

## Agent tokens

An agent that serves many people, such as a chat bot, keeps one vault per
person. It cannot create a session for each vault, and a relay that sends a
fixed `Proxy-Authorization` header cannot renew one every 7 days. An agent
token (`ks_agent_...`) is for such an agent. It belongs to the agent, not to
a vault, and works on every vault that the agent has access to. The vault
part of the proxy URL picks the vault for each request:
`http://<agent token>:<vault>@127.0.0.1:14322`. Each person gives the agent
access to their own vault, as for sessions.

Only an owner creates, sees and revokes agent tokens: on the agent's page of
the Web UI, or with `/api/v1/agents/{agent}/tokens`. Creating one in the Web
UI asks for the password again. A token is shown once, and has no expiry
unless one is given. As for API tokens and run tokens, an expiry of 0 or
less, or after the year 9999, is refused, not taken as no expiry. To rotate
the token, create a new one, put it in place, and revoke the old one: an
agent may hold several.

The proxy checks the token, and the agent's access to the vault, on every
request, in one query. A token without a vault, an unknown vault, a vault
that the agent has no access to and a token that is not valid all get the
same 407, so the answer does not tell whether a vault exists. An agent token
stops working:

- on a vault, as soon as the agent loses its access there. It works there
  again if the access is given back, since it belongs to the agent;
- when it is revoked, or expires, or the agent is deleted;
- when the owner who created it is deleted or is no longer an owner. A
  shared agent then stops at once, so create its token as an owner that
  stays. The list of agent tokens shows who created each one, and the
  confirmation for deleting a user or taking the owner role away says how
  many of their agent tokens and unused link URLs go with it.

It is for the proxy only. The Web API does not take it, so an agent with
only an agent token cannot propose services. The
[request log](/keystile/how-it-works/request-log/) names the agent token of
each row in place of a session. See
[ADR 047](https://github.com/getkeystile/keystile/blob/main/docs/adr/047-agent-tokens-for-agents-that-run-as-services.md).

## What revokes a session

A session stops working when it expires, or when one of these happens:

- Someone revokes it, in the Web UI or with the Web API.
- Its run token is revoked.
- The agent loses its access to the vault. This also deletes the agent's
  run tokens for that vault. Giving the access back does not bring them
  back.
- The agent is deleted.
- The user who created it is removed from the vault, or deleted. This also
  deletes the run tokens that the user created there. What someone made on
  a vault does not outlive their place in it.

Creating a session or a run token checks, in the same transaction, that its
creator is still in the vault. So one created as the user leaves is
refused. Changing a role, on the vault or on the instance, revokes nothing.
