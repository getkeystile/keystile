---
title: When keystile refuses a request
---

keystile refuses a host by answering `CONNECT` with 403. Its body names the
host and the vault, but most clients do not show it, so the agent sees only
an error that looks like a network failure:

| Client | What it shows |
|---|---|
| Node's `fetch` | `fetch failed` with the cause `Request was cancelled.` |
| curl, git | `CONNECT tunnel failed, response 403` |
| Python (urllib) | `Tunnel connection failed: 403 Forbidden` |
| pip | `No matching distribution found` |
| npm | `403 Forbidden - GET https://... - host_not_allowed` |

The log tab of the vault shows each refusal with the host. When the vault
takes proposals, the body also has `proposals_url`; under `keystile run`, the
agent then proposes the service it needs at
`$KEYSTILE_ENDPOINT/api/v1/session/proposals`, for a member of the vault to
approve ([Proposals](/keystile/how-it-works/proposals/)).

A request that would use an OAuth credential whose access token keystile
could not refresh gets 502 with `credential_refresh_failed`
([OAuth credentials](/keystile/how-it-works/oauth-credentials/)). The credential's
page in the Web UI shows why; a member of the vault sets it again with a new
refresh token.

An agent can ask keystile what its session allows. `GET /api/v1/session`
takes the session token (the user part of `HTTPS_PROXY`) and answers with
the vault, the agent, the vault's policy, the expiry and the services (name,
host, port, path prefix and credential keys, never values). `keystile run`
passes the address of the Web API in `KEYSTILE_ENDPOINT`, and its host in
`NO_PROXY`, so that the agent calls the Web API directly. `keystile doctor
--json`, run by the agent, checks the proxy, the session and the CA, and
lists the hosts that the session reaches, without showing the token. For an HTTPS
Web API, `keystile run` passes the trust it started with in
`KEYSTILE_ENDPOINT_CA_FILE`, since `SSL_CERT_FILE` then trusts only
keystile's CA (with curl, `--cacert "$KEYSTILE_ENDPOINT_CA_FILE"`); without it, a person checks the session on the Web UI. `keystile skills add keystile-agent` in the agent's project adds the
`keystile-agent` skill, which tells the agent all this. Otherwise tell the
agent, for example in `CLAUDE.md` or `AGENTS.md`:

```markdown
Network access goes through keystile. If a request fails with a 403, a
tunnel error or `Request was cancelled`, the host may not be allowed. Run
`keystile doctor --json`: its `session` check lists the allowed hosts. Do not
look for another way around; ask the user to allow the host, or, when the
403 or `GET $KEYSTILE_ENDPOINT/api/v1/session` has `proposals_url`, propose
it at `$KEYSTILE_ENDPOINT/api/v1/session/proposals`.
```
