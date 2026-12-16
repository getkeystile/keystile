---
title: Codex
---

keystile sends your OpenAI API key to `api.openai.com` as a bearer token,
so Codex works without holding the key.

keystile works with Codex only through an API key. When Codex logs in with
ChatGPT, it refreshes its tokens itself, so keystile cannot hold them.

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
- An OpenAI API key.

## Add the service

Use the Web API or Terraform. You need only one of them.

### With the Web API

Store the key. Paste it at the prompt and press Enter:

```sh
put_credential OPENAI_API_KEY
```

Then add the service:

```sh
curl -H "$AUTH" -d '{"name": "openai", "host": "api.openai.com",
  "auth": {"type": "bearer", "token": "OPENAI_API_KEY"}}' \
  $API/vaults/main/services
```

keystile answers with the new service as JSON.

### With Terraform

Add this to `main.tf`, and apply it as in
[Set up Terraform](/keystile/agents/#set-up-terraform), with
`TF_VAR_openai_api_key`.

```hcl
variable "openai_api_key" {
  sensitive = true
}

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

## Run it through keystile

1. Store a dummy key in Codex. You do this once:

   ```sh
   printf dummy | codex login --with-api-key
   ```

2. Start Codex:

   ```sh
   KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- codex
   ```

The vault's **Log** tab shows the requests to `api.openai.com` as
`injected`.

## Notes

### Keep the login of Codex outside keystile

`codex login --with-api-key` replaces the login in `~/.codex/auth.json`,
including a ChatGPT login. If you also use Codex outside keystile, give the
keystile one a directory of its own. Codex does not create it, so create it
first, and set `CODEX_HOME` on both commands:

```sh
mkdir -p ~/.codex-keystile
printf dummy | CODEX_HOME=~/.codex-keystile codex login --with-api-key
KEYSTILE_TOKEN=$RUN_TOKEN CODEX_HOME=~/.codex-keystile keystile run -- codex
```

### Other behavior

- `codex exec` can take the dummy key from `CODEX_API_KEY=dummy` instead of
  `codex login`.
- Codex also calls `chatgpt.com`. A `deny` vault refuses it, and Codex
  works without it.
- keystile adds the key to the WebSocket connection of Codex to
  `api.openai.com` too.
