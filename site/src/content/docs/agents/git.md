---
title: git push over HTTPS
---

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
