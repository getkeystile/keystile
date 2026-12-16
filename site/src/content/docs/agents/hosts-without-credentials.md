---
title: Hosts without credentials
---

A vault refuses every host that no service allows (the `deny` policy), so a
coding agent cannot reach package registries or documentation sites until
they are allowed. Two ways:

- Keep `deny`, and add a service with `"auth": {"type": "none"}` for each
  host that the agent needs. The agent can then send data only to those
  hosts. Service names may only contain `a-z`, `0-9` and `-`, so name them
  after the host without the dots.

  ```sh
  curl -H "$AUTH" -d '{"name": "npm", "host": "registry.npmjs.org",
    "auth": {"type": "none"}}' $API/vaults/main/services
  ```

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

  Common hosts: `registry.npmjs.org` (npm); `pypi.org` and
  `files.pythonhosted.org` (pip); `github.com`, `codeload.github.com`,
  `objects.githubusercontent.com` and `raw.githubusercontent.com` (clones,
  archives, release assets and raw files from GitHub). npm and pip were
  checked with these; for other tools, the log tab shows the hosts that were
  refused.
- Set the vault's policy to `passthrough`. Hosts without a service are then
  forwarded without credentials. The credentials are still safe, but the
  agent can send what it reads (the code, for example) to any host.

Use `deny` for agents that run unattended or read code that must not leave,
and `passthrough` for an agent that you watch and would let reach any host
anyway. Two vaults, one of each, with a run token for each, let both kinds
run side by side.
