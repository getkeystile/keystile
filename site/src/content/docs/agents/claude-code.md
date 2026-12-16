---
title: Claude Code
---

keystile sends your API key to `api.anthropic.com` in the `x-api-key`
header, so Claude Code works without holding the key.

keystile holds only an API key for Claude Code. To use a subscription, see
[With a subscription](#with-a-subscription).

## Before you begin

- The vault `main`, the agent `bot` and a run token from
  [Getting started](/keystile/start/getting-started/).
- For the Web API, `API`, `AUTH` and `put_credential` in a terminal that
  does not run the agent
  ([Setting up agents](/keystile/agents/#set-up-a-terminal-for-the-web-api)).
  For Terraform, the `main.tf` of getting started
  ([Setting up agents](/keystile/agents/#set-up-terraform)).
- `RUN_TOKEN` in the terminal of the agent
  ([Setting up agents](/keystile/agents/#set-up-the-terminal-of-the-agent)).
- An API key for the Claude API.

## Add the service

Use the Web API or Terraform. You need only one of them.

### With the Web API

Store the key. Paste it at the prompt and press Enter:

```sh
put_credential ANTHROPIC_API_KEY
```

Then add the service:

```sh
curl -H "$AUTH" -d '{"name": "anthropic", "host": "api.anthropic.com",
  "auth": {"type": "api_key", "key": "ANTHROPIC_API_KEY", "header": "x-api-key"}}' \
  $API/vaults/main/services
```

keystile answers with the new service as JSON.

### With Terraform

Add this to `main.tf`, and apply it as in
[Set up Terraform](/keystile/agents/#set-up-terraform), with
`TF_VAR_anthropic_api_key`.

```hcl
variable "anthropic_api_key" {
  sensitive = true
}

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

## Run it through keystile

Start Claude Code with a dummy key:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN ANTHROPIC_API_KEY=dummy \
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 keystile run -- claude
```

Claude Code needs only `api.anthropic.com`. Without
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, it also sends telemetry to
other hosts. A `deny` vault refuses them. Claude Code works either way, but
the **Log** tab fills with those refusals.

## Notes

### With a subscription

keystile does not hold the tokens of a subscription. Anthropic does not
allow others to collect, store or intermediate Claude.ai credentials or
session tokens. See
[Authentication and credential use](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use).

To use a subscription, let Claude Code reach the hosts it logs in and calls
the API with directly, and log in with Claude Code itself. `keystile run`
replaces any `NO_PROXY` that you set before it, so set `NO_PROXY` inside the
command, after `--`. Keep `localhost,127.0.0.1,::1`, and add the Web API's
host if it is not on this machine:

```sh
NP=localhost,127.0.0.1,::1,api.anthropic.com,claude.ai,platform.claude.com
KEYSTILE_TOKEN=$RUN_TOKEN CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  keystile run -- env NO_PROXY=$NP no_proxy=$NP claude
```

The hosts are those of the API and of logging in, from the
[network requirements](https://code.claude.com/docs/en/network-config#network-access-requirements)
of Claude Code. Claude Code reaches them directly, so the request log does
not show them. Its other requests still go through keystile.

With a dummy API key, Claude Code reached `api.anthropic.com` this way.
Logging in with a subscription was not checked.
