---
title: When keystile refuses a request
---

keystile refuses a request to a host that no service in the vault names,
unless the vault's policy is `passthrough`. This page shows what the agent
sees, how to find the refusal, and what to tell the agent.

## What the agent sees

keystile answers the agent's `CONNECT` with 403. The body names the host and
the vault, but most clients do not show it. The agent sees an error that
looks like a network failure:

| Client | What it shows |
|---|---|
| Node's `fetch` | `fetch failed` with the cause `Request was cancelled.` |
| curl, git | `CONNECT tunnel failed, response 403` |
| Python (urllib) | `Tunnel connection failed: 403 Forbidden` |
| pip | `No matching distribution found` |
| npm | `403 Forbidden - GET https://... - host_not_allowed` |

## Find the refusal

1. Open the vault's **Log** tab in the Web UI. It shows each refusal with
   the host and the reason. The Web API has the same in
   `GET /api/v1/vaults/{vault}/logs`.
2. Let the host through. Add a service for it, or set the vault's policy to
   `passthrough`. See
   [Hosts without credentials](/keystile/agents/hosts-without-credentials/).

When the vault takes proposals, the agent can also propose the service it
needs. A proposal names the credentials to create, never their values. A
person enters the values and approves the proposal on the vault's
**Proposals** tab. In a vault that Terraform manages, turn proposals off
with `proposals_enabled`. See [Proposals](/keystile/how-it-works/proposals/#where-an-agent-proposes).

## When nothing gets through

Run `keystile doctor` in the agent's place, under `keystile run`:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- keystile doctor
```

It checks the proxy variables, the proxy, the session and the CA. Each line
starts with `ok`, `warn`, `FAIL` or `skip`. A line that does not start with
`ok` says what to fix. When all is well, it looks like this:

```
ok    environment      the proxy variables are set, with a session token
ok    proxy            127.0.0.1:14322 answers
ok    session          agent bot on vault main (deny), 1 services (api.github.com:443), until ...
ok    proposals        the vault takes proposals at http://127.0.0.1:14321/api/v1/session/proposals
ok    ca               SSL_CERT_FILE is keystile's CA
ok    tls              the proxy's certificate for api.github.com is trusted (no request was sent)
```

## When a credential cannot be refreshed

A request that would use an OAuth credential gets 502 with
`credential_refresh_failed` when keystile could not refresh its access
token. The credential's page in the Web UI shows why. Set the credential
again with a new refresh token. See
[OAuth credentials](/keystile/how-it-works/oauth-credentials/).

## What the agent can check itself

The agent can run `keystile doctor --json` itself. Its `session` check
lists the hosts that the session reaches, without showing the token.

The same list is in `GET $KEYSTILE_ENDPOINT/api/v1/session`. The agent calls
it with its session token, the user part of `HTTPS_PROXY`, as a bearer
token. The answer has the vault, the agent, the vault's policy, the expiry
and the services. A service shows its name, host, port, path prefix and
credential keys, never values.

`keystile run` gives the agent the Web API's address in `KEYSTILE_ENDPOINT`.
When the Web API uses HTTPS, curl needs
`--cacert "$KEYSTILE_ENDPOINT_CA_FILE"`, because `SSL_CERT_FILE` trusts
only keystile's CA. See [Proxy flow](/keystile/how-it-works/proxy-flow/#the-agents-environment).

## Tell the agent

In the agent's project, add the `keystile-agent` skill. It tells the agent
all of the above. See [Agent skills](/keystile/agents/skills/).

```sh
keystile skills add keystile-agent
```

If the agent does not read skills, put this in its `CLAUDE.md` or
`AGENTS.md`:

```markdown
Network access goes through keystile. If a request fails with a 403, a
tunnel error or `Request was cancelled`, the host may not be allowed. Run
`keystile doctor --json`: its `session` check lists the allowed hosts. Do not
look for another way around; ask the user to allow the host, or, when the
403 or `GET $KEYSTILE_ENDPOINT/api/v1/session` has `proposals_url`, propose
it at `$KEYSTILE_ENDPOINT/api/v1/session/proposals`.
```
