---
title: Getting started
description: From a new server to an agent's first request through keystile.
---

From a new server to an agent's first request through keystile: a vault with
a GitHub token, a service for `api.github.com`, an agent, and a run token for
`keystile run`. Getting keystile is in
[deployment](https://github.com/getkeystile/keystile/blob/main/docs/deployment.md#getting-keystile), and setting up Claude Code,
Codex, gh and git in [agents](/keystile/agents/).

## Start the server

```sh
keystile init --email you@example.com        # asks for the master and owner passwords
keystile server                               # UI and API on :14321, proxy on :14322
```

## In the Web UI

Open http://127.0.0.1:14321 and log in with the owner's email and password.
Create a vault, a credential with its value, a service for `api.github.com`
that uses it (or one from a template for a common API), and an agent with
access to the vault; then create a run token on the agent's page.
A value entered in the Web UI stays out of the shell altogether.

How the UI picks its language and theme is in
[Web UI](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#web-ui). Users can also log in with
[OpenID Connect](https://github.com/getkeystile/keystile/blob/main/docs/deployment.md#log-in-with-an-openid-connect-provider).
Who can do what is in [users and roles](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#users-and-roles),
and where changes are recorded in
[record of changes](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#record-of-changes).

## With the Web API

In a shell of its own: the owner's API token can do anything, so keep it out
of the shell that runs agents, out of the environment and out of the
history. An agent that runs as the same OS user can still read the command
line and the environment of other processes while they run
(`curl -H "$AUTH"`, `KEYSTILE_TOKEN=$TOKEN tofu apply`); to keep it away from
the API token, run the agent as another OS user.

```sh
# An API token, with the owner's password (curl asks for it):
curl -u you@example.com -H 'content-type: application/json' \
  -d '{"name": "cli"}' http://127.0.0.1:14321/api/v1/tokens
read -rs TOKEN   # paste the ks_api_... token: not shown, not exported, not in the history

API=http://127.0.0.1:14321/api/v1
AUTH="Authorization: Bearer $TOKEN"
curl -H "$AUTH" -d '{"name": "main"}' $API/vaults
# The value from standard input: type {"value": "ghp_..."}, then Ctrl-D.
curl -H "$AUTH" -X PUT -d @- $API/vaults/main/credentials/GITHUB_TOKEN
curl -H "$AUTH" -d '{"name": "github", "host": "api.github.com",
  "auth": {"type": "bearer", "token": "GITHUB_TOKEN"}}' $API/vaults/main/services
curl -H "$AUTH" -d '{"name": "bot"}' $API/agents
curl -H "$AUTH" -X PUT $API/agents/bot/vaults/main

# A run token, which can only create sessions of bot on main:
KEYSTILE_TOKEN=$TOKEN keystile run-token create --name laptop --agent bot --vault main   # prints ks_run_...
```

The other routes are in [openapi.yaml](https://github.com/getkeystile/keystile/blob/main/docs/openapi.yaml).

## With Terraform

In the shell of the API token, with `KEYSTILE_ENDPOINT` set and the token
given to the command only (`KEYSTILE_TOKEN=$TOKEN tofu apply`):

```hcl
terraform {
  required_providers {
    keystile = {
      source = "getkeystile/keystile"
    }
  }
}

variable "github_token" {
  sensitive = true
}

resource "keystile_vault" "main" {
  name              = "main"
  proposals_enabled = false # Terraform manages its services
}

resource "keystile_credential" "github" {
  vault    = keystile_vault.main.name
  key      = "GITHUB_TOKEN"
  value_wo = var.github_token # write-only: kept out of the state
}

resource "keystile_service" "github" {
  vault = keystile_vault.main.name
  name  = "github"
  host  = "api.github.com"
  auth  = { type = "bearer", token = keystile_credential.github.key }
}

resource "keystile_agent" "bot" {
  name = "bot"
}

resource "keystile_agent_vault_access" "bot_main" {
  agent = keystile_agent.bot.name
  vault = keystile_vault.main.name
}
```

The resources are in the
[provider's documentation](https://github.com/getkeystile/keystile/blob/main/terraform-provider-keystile/docs/index.md),
an OAuth credential's `oauth` block in
[keystile_credential](https://github.com/getkeystile/keystile/blob/main/terraform-provider-keystile/docs/resources/credential.md).
Create the run token in the Web UI or with `keystile run-token create`, as
above.

## Run the agent

In the shell that runs the agent, the command gets a session and the proxy
environment:

```sh
read -rs RUN_TOKEN   # paste the ks_run_... token
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- curl https://api.github.com/user
```

`keystile run` takes only a run token, since the command it runs can read
whatever token it was given. To stop an agent, revoke its run token (on the
agent's page, or `keystile run-token revoke`), which also revokes its
sessions ([run tokens](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#run-tokens)). To tell one job's
requests from another's in the request log, give the session a label:
`keystile run --label job-42 -- <cmd>`
([sessions](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#sessions)).
`keystile doctor` checks the setup from either side ([cli](https://github.com/getkeystile/keystile/blob/main/docs/cli.md#doctor)).

## OAuth credentials

A credential can also be an OAuth access token that keystile refreshes before
it expires. Give the provider's token URL, the client, and a refresh token
instead of a value; keystile refreshes once to check them, and keeps the
refresh token encrypted:

```sh
read -rs REFRESH_TOKEN
jq -n --arg r "$REFRESH_TOKEN" '{oauth: {token_url: "https://oauth2.googleapis.com/token",
  client_id: "1234.apps.googleusercontent.com", token_auth: "post",
  client_secret: "...", refresh_token: $r}}' |
curl -H "$AUTH" -X PUT -d @- $API/vaults/main/credentials/GOOGLE_TOKEN
```

When you are done, `unset TOKEN AUTH REFRESH_TOKEN`, or close the shell.

With `--public-url`, the Web UI can instead connect one through the
provider's consent page ([deployment](https://github.com/getkeystile/keystile/blob/main/docs/deployment.md#connect-oauth-credentials)).
How the refreshes work is in
[OAuth credentials](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#oauth-credentials).

## When a host is refused

An agent can propose the service it needs, with the credentials to create but
never their values; a member of the vault enters the values and approves it
on the vault's Proposals tab. In a vault that Terraform manages, turn
proposals off with `proposals_enabled`. See
[proposals](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#proposals), and what an agent sees in
[agents](https://github.com/getkeystile/keystile/blob/main/docs/agents.md#when-keystile-refuses-a-request).
