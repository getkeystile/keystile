---
title: gh
---

keystile sends the token as a bearer token to `api.github.com`. gh does
nothing without a token, so it needs `GH_TOKEN=dummy`.

If you went through [getting started](/keystile/start/getting-started/), the `GITHUB_TOKEN` credential and
a service for `api.github.com` (named `github`) exist already: skip creating
them here, and the [git section](/keystile/agents/git/) uses that `GITHUB_TOKEN`.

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
