---
title: Setting up agents
sidebar:
  label: Overview
---

These pages show how to run Claude Code, Codex, gh and git through
keystile. Each page adds a credential and a service to your vault, then
starts the tool with `keystile run`. Other tools work too, when they meet
the conditions in [Other tools](#other-tools).

## Before you begin

- Finish [Getting started](/keystile/start/getting-started/). You then have
  a vault `main`, an agent `bot` with access to it, and a run token for
  `bot`.
- Decide how you add credentials and services. Each page shows the Web API
  and Terraform. You need only one of them. You can also do the same in the
  Web UI.

## How every page works

The agent never gets a credential's value. keystile adds the value upstream,
in the header that the service names, and replaces any header of the same
name that the agent sent. Most tools refuse to start without a key, so you
give them a dummy value instead, such as `GH_TOKEN=dummy`.

Each page has the same steps:

1. Add the credential and the service to the vault `main`.
2. Start the tool with `keystile run`, with the dummy value in its
   environment.

For how keystile picks the service of a request, see
[Services](/keystile/how-it-works/services/).

## Other tools

`keystile run` is not made for one tool. It puts the proxy and keystile's CA
in the tool's environment. So another tool works through keystile when it
does three things:

1. It sends HTTPS through the proxy in `HTTPS_PROXY`. For Node.js,
   `keystile run` also sets `NODE_USE_ENV_PROXY=1`.
2. It trusts keystile's CA through one of the variables that `keystile run`
   sets. See [The agent's environment](/keystile/how-it-works/proxy-flow/#the-agents-environment).
3. If it needs a credential, it sends it in a header, or as a placeholder
   that a service replaces. Give it a dummy value for a header, or the
   placeholder that the service names. See [How the credential is added](/keystile/how-it-works/services/#how-the-credential-is-added).

A tool that ignores the proxy, or pins its own certificates, does not work
through keystile.

To check a tool, run `keystile doctor` under `keystile run`:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- keystile doctor
```

Its `environment`, `proxy`, `ca` and `tls` checks show that keystile's side
works. They do not show that the tool reads the variables. So run the tool
next, and look for its requests in the vault's **Log** tab. If keystile
refuses them, see [When keystile refuses a request](/keystile/agents/refused-requests/).

`keystile skills add` always writes to `.agents/skills/`. A tool that reads
skills from there can use them as they are. See
[Agent skills](/keystile/agents/skills/).

## Set up a terminal for the Web API

Skip this section if you use Terraform or the Web UI.

Use a terminal that does not run the agent, because the API token can do
anything.

1. Set `API` and `AUTH` as in
   [Getting started](/keystile/start/getting-started/#with-the-web-api).
   The API token starts with `ks_api_`. Paste it and press Enter. Nothing is
   shown:

   ```sh
   read -rs TOKEN
   ```

   ```sh
   API=http://127.0.0.1:14321/api/v1
   AUTH="Authorization: Bearer $TOKEN"
   ```

2. Define `put_credential`. It asks for a value, stores it in the vault
   `main` under the key you give, and keeps the value out of the command
   line and the shell history:

   ```sh
   put_credential() {
     printf 'Value of %s: ' "$1" >&2
     read -rs value && echo >&2 &&
       printf '{"value": "%s"}' "$value" |
       curl -fsS -H "$AUTH" -X PUT -d @- "$API/vaults/main/credentials/$1" &&
       echo "Stored $1."
     unset value
   }
   ```

   Nothing is shown while you paste the value:

   ```
   $ put_credential OPENAI_API_KEY
   Value of OPENAI_API_KEY:
   Stored OPENAI_API_KEY.
   ```

   If curl prints `The requested URL returned error: 401`, `AUTH` does not
   hold a valid API token.

   `put_credential` does not escape the value for JSON. Enter a value that
   contains `"` or `\` in the Web UI instead.

When you are done, run `unset TOKEN AUTH`, or close the terminal.

## Set up Terraform

Skip this section if you use the Web API or the Web UI.

The Terraform examples add to the `main.tf` of
[Getting started](/keystile/start/getting-started/#with-terraform), and use
its `keystile_vault.main` resource. Each secret goes in a write-only
attribute (`value_wo`) from a sensitive variable, so it stays out of the
state. Declare the variable next to the resources, as getting started does
for `github_token`.

Use the terminal of getting started's
[With Terraform](/keystile/start/getting-started/#with-terraform), with
`TOKEN` set and the provider configured (steps 1 and 3). `tofu apply` asks
for every variable that has no value, and shows what you type. So pass each
secret with `TF_VAR_<name>` on every apply, `github_token` too. keystile
uses a write-only value only when it creates the credential, so give the
same GitHub token again.

For example, to add the key of [Claude Code](/keystile/agents/claude-code/),
paste the GitHub token, then the new key, pressing Enter after each. Nothing
is shown:

```sh
read -rs GH_TOKEN
```

```sh
read -rs VALUE
```

```sh
TF_VAR_github_token=$GH_TOKEN TF_VAR_anthropic_api_key=$VALUE \
  KEYSTILE_TOKEN=$TOKEN tofu apply
unset GH_TOKEN VALUE
```

## Set up the terminal of the agent

In the terminal that runs the agent, read the run token into `RUN_TOKEN`.
It starts with `ks_run_`. Paste it and press Enter. Nothing is shown:

```sh
read -rs RUN_TOKEN
```

The commands on each page start with `KEYSTILE_TOKEN=$RUN_TOKEN`.

## What was tested

The examples were checked on macOS with fake credential values, with
Claude Code 2.1.337, Codex 0.167.0, gh 2.103.0, git 2.56.1, npm on Node 26
and pip. Each tool's request reached the upstream with the value from
keystile in place of the dummy, and the upstream refused the fake value.
Each page says what was not checked. No other tool was tested.
