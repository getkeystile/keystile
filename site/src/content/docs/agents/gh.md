---
title: gh
---

keystile sends your GitHub token to `api.github.com` as a bearer token, so
gh works without holding the token.

## Before you begin

- The vault `main`, the agent `bot` and a run token from
  [Getting started](/keystile/start/getting-started/).
- `RUN_TOKEN` in the terminal of the agent
  ([Setting up agents](/keystile/agents/#set-up-the-terminal-of-the-agent)).
- gh 2.102 or later on macOS. See [Notes](#notes).

## Add the service

Getting started already created what gh needs: the credential
`GITHUB_TOKEN` and the service `github` for `api.github.com`. There is
nothing to add.

If you removed them, create them again as in
[Getting started](/keystile/start/getting-started/). gh needs a token that
can read the repositories you use.

## Run it through keystile

gh does nothing without a token, so give it `GH_TOKEN=dummy`:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN GH_TOKEN=dummy keystile run -- gh pr list
```

gh lists the pull requests of the repository in the current directory. The
vault's **Log** tab shows the requests to `api.github.com` as `injected`.

## Notes

gh is written in Go. On macOS, gh 2.86, built with Go 1.25, ignored
`SSL_CERT_FILE` and failed with
`x509: "api.github.com" certificate is not trusted`. gh 2.102 and later,
built with Go 1.27, worked. Other Go tools on macOS may need a recent build
too.
