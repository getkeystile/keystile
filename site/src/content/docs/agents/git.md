---
title: git push over HTTPS
---

keystile logs git in to `github.com` with basic auth, using your GitHub
token as the password, so git can push without holding the token.

In keystile, the user name of a basic service is a credential too. For
GitHub, the user name is `x-access-token`.

## Before you begin

- The vault `main`, the agent `bot` and a run token from
  [Getting started](/keystile/start/getting-started/). The credential
  `GITHUB_TOKEN` of getting started is the password. Its token needs to be
  able to push to the repository.
- For the Web API, `API` and `AUTH` in a terminal that does not run the
  agent
  ([Setting up agents](/keystile/agents/#set-up-a-terminal-for-the-web-api)).
  For Terraform, the `main.tf` of getting started
  ([Setting up agents](/keystile/agents/#set-up-terraform)).
- `RUN_TOKEN` in the terminal of the agent
  ([Setting up agents](/keystile/agents/#set-up-the-terminal-of-the-agent)).
- A repository whose remote uses HTTPS. See [Notes](#notes) for SSH remotes.

## Add the service

Use the Web API or Terraform. You need only one of them.

### With the Web API

Store the user name, then add the service:

```sh
printf '{"value": "x-access-token"}' |
  curl -H "$AUTH" -X PUT -d @- $API/vaults/main/credentials/GITHUB_GIT_USER
curl -H "$AUTH" -d '{"name": "github-git", "host": "github.com",
  "auth": {"type": "basic", "username": "GITHUB_GIT_USER", "password": "GITHUB_TOKEN"}}' \
  $API/vaults/main/services
```

keystile answers the second command with the new service as JSON.

### With Terraform

Add this to `main.tf`, and apply it as in
[Set up Terraform](/keystile/agents/#set-up-terraform):

```hcl
resource "keystile_credential" "github_git_user" {
  vault = keystile_vault.main.name
  key   = "GITHUB_GIT_USER"
  value = "x-access-token" # not a secret, so it may stay in the state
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

## Run it through keystile

git needs no dummy value. keystile adds the header to every request to
`github.com`, so git never asks for a password:

```sh
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- git push origin HEAD
```

The vault's **Log** tab shows the requests to `github.com` as `injected`.

## Notes

A remote over SSH, such as `git@github.com:...`, does not go through the
proxy. To push it through keystile, rewrite it to HTTPS in the repository:

```sh
git config url."https://github.com/".insteadOf git@github.com:
```
