---
title: Codex
---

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
