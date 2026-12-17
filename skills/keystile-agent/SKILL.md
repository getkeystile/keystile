---
name: keystile-agent
description: >-
  Work behind keystile, the proxy that adds credentials to an agent's HTTPS
  requests. Use when HTTPS_PROXY holds a ks_sess_ token or KEYSTILE_ENDPOINT
  is set, when an API key in the environment is a dummy, or when a request
  fails with 403, a CONNECT or tunnel error, `Request was cancelled` or a
  certificate error. Read it before trying to get around a refused host or
  a missing credential.
---

# Working behind keystile

Your network traffic goes through keystile's proxy (`HTTPS_PROXY`). keystile
adds the real credentials upstream, so you never hold them and never need
them.

## Rules

- **Never read, ask for, print or store a credential.** No API key, token,
  password or keystile's master password, and nothing from keystile's data
  directory. Do not print `KEYSTILE_TOKEN`, nor `HTTPS_PROXY` (its user part
  is your session token), nor write them to files or logs. Why: keystile
  exists so that an agent cannot leak what it never sees.
- **A dummy value is correct.** `OPENAI_API_KEY=dummy`, `GH_TOKEN=dummy`
  and the like are on purpose: keystile replaces the header upstream. Do not
  look for the real value or swap it in.
- **Do not get around the proxy.** No unsetting `HTTPS_PROXY`, no `NO_PROXY`
  for a refused host, no switching to SSH, no other tokens or hosts. Why: the
  vault's members decide which hosts you may reach; a way around is a leak.

## When a request fails

A host that no service allows is refused with 403 on `CONNECT`. Most clients
show only a network error (`CONNECT tunnel failed, response 403`,
`Tunnel connection failed: 403`, `fetch failed` with `Request was cancelled`).

1. Run `keystile doctor --json`. It checks the proxy variables, the proxy,
   your session and the CA, and prints no secret. Read every check whose
   `status` is `fail` or `warn`, and its `fix`. Exit code 3 means a check
   failed. `keystile <command> --help` lists the options.
2. The `session` check lists the hosts that your session reaches (as
   `host:port`). If it fails and its `fix` asks for a person, ask the user to
   check your session on keystile's Web UI.
3. If the host is not in that list, stop and ask the user to allow it (a service for
   the host in the vault). Say which host and why you need it. If the vault
   takes proposals (the `proposals` check of `keystile doctor` passes, or the
   403 or `GET $KEYSTILE_ENDPOINT/api/v1/session` has `proposals_url`), you
   may propose the service at `$KEYSTILE_ENDPOINT/api/v1/session/proposals`
   instead, with your session token (the user part of `HTTPS_PROXY`) as a
   bearer token: `{"services": [<service>], "credentials": [{"key": "NAME",
   "description": "..."}], "message": "why"}`. Never put a credential's value
   in a proposal; the person who approves enters it. For an OAuth credential,
   a slot may add `"oauth": {"authorize_url", "token_url", "client_id",
   "token_auth", "scopes"}` from the provider's documents, never a secret;
   the person connects it when approving. keystile needs a refresh token:
   for Google, add `access_type=offline&prompt=consent` to the
   authorization URL. Then
   tell the user, and wait: check `GET /api/v1/session/proposals/{id}`, and once it is `approved`, the
   service works as it is. These calls go to `KEYSTILE_ENDPOINT` directly,
   not through the proxy (its host is in `NO_PROXY`). If it is `https://`,
   send them with `--cacert "$KEYSTILE_ENDPOINT_CA_FILE"`: `SSL_CERT_FILE`
   trusts only keystile's CA.
4. If the session expired (`unauthorized`), ask the user to start you again
   with `keystile run`.
5. A 502 with the header `X-Keystile-Error: credential_refresh_failed` means
   that keystile could not refresh an OAuth credential. It may pass: try
   again after 30 seconds, and if it keeps failing, ask the user to set the
   credential again.

More: https://getkeystile.github.io/keystile/agents/
