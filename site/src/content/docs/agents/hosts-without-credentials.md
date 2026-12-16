---
title: Hosts without credentials
---

A coding agent often needs hosts that take no credential, such as package
registries and documentation sites. This page shows two ways to let it
reach them.

A vault refuses every host that no service names. This is the `deny`
policy, the default for a new vault. There are two ways to allow other
hosts:

- Keep `deny`, and add a service without credentials for each host. The
  agent can then send data only to those hosts.
- Set the vault's policy to `passthrough`. The agent can then reach any
  host.

## Before you begin

- The vault `main` from [Getting started](/keystile/start/getting-started/).
- For the Web API, `API` and `AUTH` in a terminal that does not run the
  agent
  ([Setting up agents](/keystile/agents/#set-up-a-terminal-for-the-web-api)).
  For Terraform, the `main.tf` of getting started
  ([Setting up agents](/keystile/agents/#set-up-terraform)).

## Allow each host with a service

Add a service with the auth type `none` for each host. Use the Web API or
Terraform. You need only one of them.

With the Web API, add one service per host:

```sh
curl -H "$AUTH" -d '{"name": "npm", "host": "registry.npmjs.org",
  "auth": {"type": "none"}}' $API/vaults/main/services
```

With Terraform, add this to `main.tf` and run `tofu apply`:

```hcl
resource "keystile_service" "open" {
  for_each = {
    npm        = "registry.npmjs.org"
    pypi       = "pypi.org"
    pypi-files = "files.pythonhosted.org"
  }
  vault = keystile_vault.main.name
  name  = each.key
  host  = each.value
  auth  = { type = "none" }
}
```

A service name may contain only `a-z`, `0-9` and `-`, such as `npm` or
`pypi-files`.

These hosts are common:

| Tool | Hosts |
|---|---|
| npm | `registry.npmjs.org` |
| pip | `pypi.org`, `files.pythonhosted.org` |
| Clones, archives, release assets and raw files from GitHub | `github.com`, `codeload.github.com`, `objects.githubusercontent.com`, `raw.githubusercontent.com` |

npm and pip were checked with these hosts. For other tools, the vault's
**Log** tab shows the hosts that keystile refused.

## Let every host through

Set the vault's policy to `passthrough`. In the Web UI, open the vault's
**Vault settings** and choose **Pass through without credentials** for
**Hosts that no service matches**. In the Web API and in Terraform, set
`unmatched_host_policy` of the vault. keystile then forwards a request to a
host without a service unchanged.

keystile still adds credentials only to the hosts of their services. But the
agent can send what it reads, such as your code, to any host.

## Which to choose

Use `deny` for an agent that runs unattended, or that reads code that must
not leave. Use `passthrough` for an agent that you watch, and that you would
let reach any host anyway.

To run both kinds side by side, create two vaults, one of each, with a run
token for each.
