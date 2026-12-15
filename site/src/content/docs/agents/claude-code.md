---
title: Claude Code
description: Running Claude Code behind keystile, with an API key or a subscription.
---

keystile holds only an API key for Claude Code.

## With an API key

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

## With a subscription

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

