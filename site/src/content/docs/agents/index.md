---
title: Setting up agents
description: The services, credentials and dummy values that an agent needs behind keystile.
sidebar:
  label: Overview
---

How to set up Claude Code, Codex, gh and git with keystile: the services and
credentials to create, the dummy values that the agent needs, how to start
it, and which hosts to allow. What an agent sees when keystile refuses a
request is in [When keystile refuses a request](/keystile/agents/refused-requests/).

The examples were checked with fake credential values, on macOS, with
Claude Code 2.1.337, Codex 0.167.0, gh 2.103.0, git 2.56.1, npm on Node 26 and
pip: each tool's request reached the upstream with the value from keystile
in place of the dummy, and the upstream refused the fake value. The parts
that were not checked say so.

## The pattern

The agent never gets the real value. keystile sets the header of the
service's auth type and replaces any header of the same name that the agent
sent. Most tools refuse to start without a key, so the agent gets a dummy
value instead, such as `ANTHROPIC_API_KEY=dummy`.

For each agent:

1. A member of the vault creates the credential and the service in it, in the
   Web UI, with the Web API or with Terraform.
2. A member of the vault gives the agent access to it and creates a run token
   ([getting started](/keystile/start/getting-started/)).
3. The agent starts with `keystile run`, with the dummy value in its
   environment. `RUN_TOKEN` is the run token, read with `read -rs RUN_TOKEN`
   in the shell that runs the agent, as in
   [getting started](/keystile/start/getting-started/#run-the-agent):

   ```sh
   KEYSTILE_TOKEN=$RUN_TOKEN ANTHROPIC_API_KEY=dummy keystile run -- claude
   ```

The API examples assume `API` and `AUTH` as in
[getting started](/keystile/start/getting-started/#with-the-web-api), in a terminal
that does not run the agent, and a vault named `main`. If you ran
`unset TOKEN AUTH` after that, run `read -rs TOKEN` and
`AUTH="Authorization: Bearer $TOKEN"` again. The examples read each value
from the terminal without echoing it, so that it stays out of the command
line and the shell history:

```sh
# put_credential KEY: reads the value from the terminal and stores it as KEY
put_credential() {
  read -rs value && printf '{"value": "%s"}' "$value" |
    curl -sS -H "$AUTH" -X PUT -d @- "$API/vaults/main/credentials/$1"
  unset value
}
```

`put_credential` does not escape the value for JSON, so enter a value that
contains `"` or `\` in the Web UI instead.

The Terraform examples assume the `keystile_vault.main` resource of
[getting started](/keystile/start/getting-started/#with-terraform), and pass values in write-only attributes (`value_wo`) from sensitive
variables.
