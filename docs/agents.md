# Setting up agents

How to set up Claude Code, Codex, gh and git with keystile: the services and
credentials to create, the dummy values that the agent needs, how to start
it, and which hosts to allow. The last section covers what an agent sees
when keystile refuses a request.

The examples were checked with fake credential values, on macOS, with
Claude Code 2.1.337, Codex 0.167.0, gh 2.103.0, git 2.56.1, npm on Node 26 and
pip: each tool's request reached the upstream with the value from keystile
in place of the dummy, and the upstream refused the fake value. The parts
that were not checked say so.

## The pattern

The agent never gets the real value. keystile sets the header of the
service's auth type and replaces any header of the same name that the agent
sent. Most tools refuse to start without a key, so the agent gets a dummy
value instead, such as `ANTHROPIC_API_KEY=dummy`.

For each agent below:

1. A member of the vault creates the credential and the service in it, in the
   Web UI, with the Web API or with Terraform.
2. A member of the vault gives the agent access to it and creates a run token
   ([getting started](getting-started.md)).
3. The agent starts with `keystile run`, with the dummy value in its
   environment. `RUN_TOKEN` is the run token, read with `read -rs RUN_TOKEN`
   in the shell that runs the agent, as in
   [getting started](getting-started.md#run-the-agent):

   ```sh
   KEYSTILE_TOKEN=$RUN_TOKEN ANTHROPIC_API_KEY=dummy keystile run -- claude
   ```

The API examples assume `API` and `AUTH` as in
[getting started](getting-started.md#with-the-web-api), in a terminal
that does not run the agent, and a vault named `main`. If you ran
`unset TOKEN AUTH` after that, run `read -rs TOKEN` and
`AUTH="Authorization: Bearer $TOKEN"` again. The examples read each value
from the terminal without echoing it, so that it stays out of the command
line and the shell history:

```sh
# put_credential KEY: reads the value from the terminal and stores it as KEY
put_credential() {
  read -rs value && printf '{"value": "%s"}' "$value" |
    curl -sS -H "$AUTH" -X PUT -d @- "$API/vaults/main/credentials/$1"
  unset value
}
```

`put_credential` does not escape the value for JSON, so enter a value that
contains `"` or `\` in the Web UI instead.

The Terraform examples assume the `keystile_vault.main` resource of
[getting started](getting-started.md#with-terraform), and pass values in write-only attributes (`value_wo`) from sensitive
variables.

## Claude Code

keystile holds only an API key for Claude Code.

### With an API key

keystile sends the key in `x-api-key` to `api.anthropic.com`.

```sh
put_credential ANTHROPIC_API_KEY
curl -H "$AUTH" -d '{"name": "anthropic", "host": "api.anthropic.com",
  "auth": {"type": "api_key", "key": "ANTHROPIC_API_KEY", "header": "x-api-key"}}' \
  $API/vaults/main/services
```

```hcl
resource "keystile_credential" "anthropic" {
  vault    = keystile_vault.main.name
  key      = "ANTHROPIC_API_KEY"
  value_wo = var.anthropic_api_key
}

resource "keystile_service" "anthropic" {
  vault = keystile_vault.main.name
  name  = "anthropic"
  host  = "api.anthropic.com"
  auth = {
    type   = "api_key"
    key    = keystile_credential.anthropic.key
    header = "x-api-key"
  }
}
```

```sh
KEYSTILE_TOKEN=$RUN_TOKEN ANTHROPIC_API_KEY=dummy \
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 keystile run -- claude
```

Claude Code needs only `api.anthropic.com`. Without
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, it also sends telemetry to
other hosts, which a vault with the `deny` policy refuses; Claude Code works
either way, but the log fills with those refusals.

### With a subscription

keystile does not hold a subscription's tokens: Anthropic does not allow
others to collect, store or intermediate Claude.ai credentials or session
tokens ([Authentication and credential use](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use)).
To use a subscription, leave the hosts that Claude Code logs in and calls
the API with out of the proxy, and log in with Claude Code itself.
`keystile run` sets `NO_PROXY` for the command and drops the one it was
started with, so set it after `--`, with the Web API's host when it is not
loopback:

```sh
NP=localhost,127.0.0.1,::1,api.anthropic.com,claude.ai,platform.claude.com
KEYSTILE_TOKEN=$RUN_TOKEN CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  keystile run -- env NO_PROXY=$NP no_proxy=$NP claude
```

The hosts are those of the API and of logging in in Claude Code's
[network requirements](https://code.claude.com/docs/en/network-config#network-access-requirements).
Claude Code reaches them directly, so the request log does not show them;
its other requests still go through keystile. With a dummy API key, Claude
Code reached `api.anthropic.com` this way; logging in with a subscription was
not checked.

## Codex

Only with an API key. When Codex logs in with ChatGPT, it refreshes its
tokens itself, and keystile cannot hold them. keystile sends the key as a
bearer token to `api.openai.com`.

```sh
put_credential OPENAI_API_KEY
curl -H "$AUTH" -d '{"name": "openai", "host": "api.openai.com",
  "auth": {"type": "bearer", "token": "OPENAI_API_KEY"}}' \
  $API/vaults/main/services
```

```hcl
resource "keystile_credential" "openai" {
  vault    = keystile_vault.main.name
  key      = "OPENAI_API_KEY"
  value_wo = var.openai_api_key
}

resource "keystile_service" "openai" {
  vault = keystile_vault.main.name
  name  = "openai"
  host  = "api.openai.com"
  auth  = { type = "bearer", token = keystile_credential.openai.key }
}
```

Store a dummy key in Codex once, then start it:

```sh
printf dummy | codex login --with-api-key
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- codex
```

`codex login --with-api-key` replaces the login in `~/.codex/auth.json`,
including a ChatGPT login. If you also use Codex outside keystile, give the
keystile one a directory of its own: create it (Codex does not), and set
`CODEX_HOME` on both commands:

```sh
mkdir -p ~/.codex-keystile
printf dummy | CODEX_HOME=~/.codex-keystile codex login --with-api-key
KEYSTILE_TOKEN=$RUN_TOKEN CODEX_HOME=~/.codex-keystile keystile run -- codex
```

`codex exec` also takes the key from `CODEX_API_KEY=dummy`. Codex also tries
`chatgpt.com`, which a `deny` vault refuses; it works without it. Its
WebSocket connection to `api.openai.com` gets the header as well.

## gh

keystile sends the token as a bearer token to `api.github.com`. gh does
nothing without a token, so it needs `GH_TOKEN=dummy`.

If you went through [getting started](getting-started.md), the `GITHUB_TOKEN` credential and
a service for `api.github.com` (named `github`) exist already: skip creating
them here, and the git section below uses that `GITHUB_TOKEN`.

```sh
put_credential GITHUB_TOKEN
curl -H "$AUTH" -d '{"name": "github-api", "host": "api.github.com",
  "auth": {"type": "bearer", "token": "GITHUB_TOKEN"}}' \
  $API/vaults/main/services
```

```hcl
resource "keystile_credential" "github" {
  vault    = keystile_vault.main.name
  key      = "GITHUB_TOKEN"
  value_wo = var.github_token
}

resource "keystile_service" "github_api" {
  vault = keystile_vault.main.name
  name  = "github-api"
  host  = "api.github.com"
  auth  = { type = "bearer", token = keystile_credential.github.key }
}
```

```sh
KEYSTILE_TOKEN=$RUN_TOKEN GH_TOKEN=dummy keystile run -- gh pr list
```

gh is written in Go. On macOS, gh 2.86 (built with Go 1.25) ignored
`SSL_CERT_FILE` and failed with `x509: "api.github.com" certificate is not
trusted`; gh 2.102 and later (Go 1.27) worked. Other Go tools on macOS may
need a recent build too.

## git push over HTTPS

git authenticates to `github.com` with basic auth. In keystile, the user
name of a basic service is a credential too, so create one for the user name
`x-access-token`, and use the token of the gh section as the password:

```sh
printf '{"value": "x-access-token"}' |
  curl -H "$AUTH" -X PUT -d @- $API/vaults/main/credentials/GITHUB_GIT_USER
curl -H "$AUTH" -d '{"name": "github-git", "host": "github.com",
  "auth": {"type": "basic", "username": "GITHUB_GIT_USER", "password": "GITHUB_TOKEN"}}' \
  $API/vaults/main/services
```

```hcl
resource "keystile_credential" "github_git_user" {
  vault = keystile_vault.main.name
  key   = "GITHUB_GIT_USER"
  value = "x-access-token"
}

resource "keystile_service" "github_git" {
  vault = keystile_vault.main.name
  name  = "github-git"
  host  = "github.com"
  auth = {
    type     = "basic"
    username = keystile_credential.github_git_user.key
    password = keystile_credential.github.key
  }
}
```

git needs no dummy: keystile adds the header to every request to
`github.com`, so git never asks for a password.

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- git push origin HEAD
```

Remotes must use HTTPS. SSH (`git@github.com:...`) does not go through the
proxy; `git config --global url."https://github.com/".insteadOf
git@github.com:` rewrites such remotes.

## Hosts without credentials

A vault refuses every host that no service allows (the `deny` policy), so a
coding agent cannot reach package registries or documentation sites until
they are allowed. Two ways:

- Keep `deny`, and add a service with `"auth": {"type": "none"}` for each
  host that the agent needs. The agent can then send data only to those
  hosts. Service names may only contain `a-z`, `0-9` and `-`, so name them
  after the host without the dots.

  ```sh
  curl -H "$AUTH" -d '{"name": "npm", "host": "registry.npmjs.org",
    "auth": {"type": "none"}}' $API/vaults/main/services
  ```

  ```hcl
  resource "keystile_service" "open" {
    for_each = {
      npm        = "registry.npmjs.org"
      pypi       = "pypi.org"
      pypi-files = "files.pythonhosted.org"
    }
    vault = keystile_vault.main.name
    name  = each.key
    host  = each.value
    auth  = { type = "none" }
  }
  ```

  Common hosts: `registry.npmjs.org` (npm); `pypi.org` and
  `files.pythonhosted.org` (pip); `github.com`, `codeload.github.com`,
  `objects.githubusercontent.com` and `raw.githubusercontent.com` (clones,
  archives, release assets and raw files from GitHub). npm and pip were
  checked with these; for other tools, the log tab shows the hosts that were
  refused.
- Set the vault's policy to `passthrough`. Hosts without a service are then
  forwarded without credentials. The credentials are still safe, but the
  agent can send what it reads (the code, for example) to any host.

Use `deny` for agents that run unattended or read code that must not leave,
and `passthrough` for an agent that you watch and would let reach any host
anyway. Two vaults, one of each, with a run token for each, let both kinds
run side by side.

## When keystile refuses a request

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
approve ([Proposals](architecture.md#proposals)).

A request that would use an OAuth credential whose access token keystile
could not refresh gets 502 with `credential_refresh_failed`
([OAuth credentials](architecture.md#oauth-credentials)). The credential's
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

## Agent skills

keystile ships two [agent skills](../skills/): `keystile-agent`, for an agent
that runs behind keystile (never to read credentials, not to get around the
proxy, what to do when a host is refused), and `keystile-setup`, for an
agent that helps you set keystile up. `keystile skills add [NAME...]` puts
the ones of its version (both, unless you name them) into the project's
`.agents/skills/`, and into `.claude/skills/` when the project has `.claude/`
or Claude Code is installed. In the agent's project, run `keystile skills add
keystile-agent`. Run it again after updating keystile; a skill you changed is
kept unless you pass `--force`. From this repository, `npx skills add getkeystile/keystile`
installs them too.
