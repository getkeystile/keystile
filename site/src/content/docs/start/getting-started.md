---
title: Getting started
---

This guide takes you from a new install to an agent's first request through
keystile. You store a GitHub token in keystile, then run `curl` so that it
calls the GitHub API without ever seeing the token. It takes about 10 minutes.

## Before you begin

- keystile on your `PATH` ([Install](/keystile/start/install/)).
  `keystile --version` prints its version.
- A GitHub token, such as a
  [fine-grained personal access token](https://github.com/settings/personal-access-tokens).
  To only try keystile out, any string will do: GitHub then answers
  `Bad credentials`.
- `curl`.

## Words used on this page

- A **vault** holds credentials and services.
- A **credential** is a secret value, such as your GitHub token.
- A **service** names a host and the credential that keystile adds to
  requests for it.
- An **agent** is a program that you let use a vault. It gets a
  short-lived session, never a credential.
- A **run token** lets `keystile run` start sessions for one agent on one
  vault.

## Create the database

```sh
keystile init --email you@example.com
```

`init` asks for two passwords, each twice and of at least 12 characters:

- The **master password** encrypts the credentials. The server asks for it
  each time it starts. Keep it somewhere safe: without it, nobody can
  decrypt the credentials. See
  [Give the server the master password](/keystile/deploy/master-password/).
- The **owner password** is your password for the Web UI.

It ends with `Initialized keystile in <directory>.`

## Start the server

```sh
keystile server
```

The server asks for the master password, then logs where it listens:

```
keystile: [INFO] proxy listening on 127.0.0.1:14322
keystile: [INFO] API listening on 127.0.0.1:14321
```

Port 14321 serves the Web UI and the Web API, and port 14322 is the proxy.
The server keeps running. Leave it there, and open another terminal for the
next steps.

## Create a vault, a service and an agent

You create a vault `main` with your token, a service for `api.github.com`,
an agent `bot` with access to the vault, and a run token for `bot`.

Pick one of the three ways below. Each creates the same vault, so do only
one. The Web UI is the simplest. The Web API and Terraform are for scripts
and for agents that set keystile up.

### In the Web UI

Open http://127.0.0.1:14321 and log in with your email and the owner
password.

1. Select **Add vault**. Name it `main`, keep **Deny** for hosts that no
   service matches, and select **Add**.
2. In the vault's menu, open **Credentials** and select
   **Set a credential**. Enter `GITHUB_TOKEN` as the key and your token as
   the value, then select **Save**. keystile encrypts the value, and nobody
   can read it back.
3. Open **Services** and select **Add service**. Enter `github` as the name
   and `api.github.com` as the host. Keep **Bearer** and the credential
   `GITHUB_TOKEN`, then select **Save**.
4. Open **Agents**, select **Add agent**, name it `bot` and select **Add**.
5. Open **All vaults**, then `main`, then **Access**, and select
   **Give access**. Choose `bot` and select **Add**.
6. Open **Agents**, then `bot`, and select **Create run token**. Name it
   `laptop` and select **Create run token**.
7. Copy the token, which starts with `ks_run_`. It is shown only once.

### With the Web API

:::caution
The owner's API token can do anything. Use a terminal that does not run
agents, and keep the token out of the environment. To keep it from an agent
that runs as the same OS user, see
[Keep agents apart from the server](/keystile/deploy/keep-agents-apart/).
:::

1. Create an API token. curl asks for the owner password:

   ```sh
   curl -u you@example.com -H 'content-type: application/json' \
     -d '{"name": "cli"}' http://127.0.0.1:14321/api/v1/tokens
   ```

   The answer is JSON. Its `"token"` field starts with `ks_api_`. Paste it
   and press Enter. Nothing is shown:

   ```sh
   read -rs TOKEN
   ```

   Then set the variables that the next steps use:

   ```sh
   API=http://127.0.0.1:14321/api/v1
   AUTH="Authorization: Bearer $TOKEN"
   ```

2. Create the vault, store your GitHub token in it, and add the service:

   ```sh
   curl -H "$AUTH" -d '{"name": "main"}' $API/vaults
   ```

   Paste your GitHub token and press Enter. Nothing is shown:

   ```sh
   read -rs VALUE
   ```

   Then store it, and add the service:

   ```sh
   printf '{"value": "%s"}' "$VALUE" |
     curl -H "$AUTH" -X PUT -d @- $API/vaults/main/credentials/GITHUB_TOKEN
   unset VALUE
   curl -H "$AUTH" -d '{"name": "github", "host": "api.github.com",
     "auth": {"type": "bearer", "token": "GITHUB_TOKEN"}}' $API/vaults/main/services
   ```

3. Create the agent and give it access to the vault:

   ```sh
   curl -H "$AUTH" -d '{"name": "bot"}' $API/agents
   curl -H "$AUTH" -X PUT $API/agents/bot/vaults/main
   ```

4. Create a run token for `bot` on `main`. It prints `ks_run_...`:

   ```sh
   KEYSTILE_TOKEN=$TOKEN keystile run-token create --name laptop --agent bot --vault main
   ```

Keep this terminal for the Web API examples of
[Setting up agents](/keystile/agents/). When you no longer need the token,
run `unset TOKEN AUTH` or close the terminal. The other routes are in
[openapi.yaml](https://github.com/getkeystile/keystile/blob/main/docs/openapi.yaml).

### With Terraform

You need OpenTofu or Terraform 1.11 or later. The credential's value is
write-only, and older versions do not support that.

1. Create an API token and read it into `TOKEN`, as in
   [step 1 of the Web API](#with-the-web-api).
2. In an empty directory, save this as `main.tf`:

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

3. Tell the provider where keystile is, and download the provider:

   ```sh
   export KEYSTILE_ENDPOINT=http://127.0.0.1:14321
   tofu init
   ```

   It ends with `OpenTofu has been successfully initialized!`

4. Apply the configuration. Paste your GitHub token and press Enter.
   Nothing is shown:

   ```sh
   read -rs VALUE
   ```

   Then give it and the API token to this command only:

   ```sh
   TF_VAR_github_token=$VALUE KEYSTILE_TOKEN=$TOKEN tofu apply
   unset VALUE
   ```

   It shows the plan, `Plan: 5 to add, 0 to change, 0 to destroy.`, and
   asks you to confirm. Enter `yes`.

5. Create a run token for `bot` on `main`. It prints `ks_run_...`:

   ```sh
   KEYSTILE_TOKEN=$TOKEN keystile run-token create --name laptop --agent bot --vault main
   ```

With Terraform, run `terraform` in place of `tofu`.

The resources are in the
[provider's documentation](https://github.com/getkeystile/keystile/blob/main/terraform-provider-keystile/docs/index.md).

## Run the agent

Open a terminal other than the server's, and not the one that holds
`TOKEN`. Paste the run token and press Enter. Nothing is shown:

```sh
read -rs RUN_TOKEN
```

Then run `curl` through keystile:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- curl https://api.github.com/user
```

With a real token, curl prints your GitHub user as JSON, starting with
`"login"`. With a made-up token, GitHub answers
`"message": "Bad credentials"`. Either way, keystile added the token on
the way, and curl never had it. The vault's **Log** tab shows the request
as `GET https://api.github.com/user` with the result `injected`.

Now try a host that no service names:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- curl https://example.com/
```

```
curl: (56) CONNECT tunnel failed, response 403
```

The vault refuses every host that no service names. The **Log** tab shows
the request as `403 denied`.

If something else fails, run `keystile doctor` the same way. Each line
starts with `ok` or `FAIL` and says what to fix:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- keystile doctor
```

## Next steps

- Set up a coding agent: [Claude Code, Codex, gh or git](/keystile/agents/).
- Let an agent reach npm, PyPI and other hosts that need no credential:
  [Hosts without credentials](/keystile/agents/hosts-without-credentials/).
- Let an agent propose the service it needs when a host is refused:
  [When keystile refuses a request](/keystile/agents/refused-requests/).
- Add an OAuth credential that keystile refreshes:
  [Connect OAuth credentials](/keystile/deploy/oauth-credentials/).
- Run keystile on a server for a team:
  [Deploy keystile](/keystile/deploy/).

To stop the agent, revoke its run token on the agent's page. Its sessions
end with it.
