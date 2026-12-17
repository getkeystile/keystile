---
name: keystile-setup
description: >-
  Help a person set up keystile, the proxy that keeps credentials away from
  AI agents: install and start the server, create vaults, services and
  agents, explain how to create run tokens, start an agent with `keystile run`, and find out why
  something does not work with `keystile doctor`. Use when the user asks to
  set up, configure, check or debug keystile, or to put an agent or a tool
  (Claude Code, Codex, gh, git, npm, pip) behind it.
---

# Setting up keystile

keystile holds credentials in vaults and adds them to an agent's requests
through its proxy. You help the person who owns it; the agent that runs
behind it has the `keystile-agent` skill.

## Rules

- **The person enters every secret themselves.** Never ask for a credential
  value, an API token, a run token or the master password, never put one on
  a command line, in a file or in the chat, and never read keystile's data
  directory. Have the person type values in the Web UI, or into
  `read -rs VAR` in their own terminal, as the docs show. Why: what you see
  can leak through your context, logs or tools.
- **Ask before you change or revoke anything** (a vault's policy, a service,
  a run token). Commands do not ask for confirmation.
- **Prefer `deny`.** A vault refuses hosts without a service; add a service
  per host rather than turning the policy to `passthrough`.

## Driving the command line

- Run `keystile <command> --json`: one JSON object on standard output,
  `{"ok": true, "data"}` or `{"ok": false, "error": {"code", "message",
  "hint"}}`. Read `error.code` and `hint`, not the text. It never prompts;
  `input_required` means a password must come from a file or a variable the
  person sets.
- The commands and options are in `keystile --help` and `keystile <command>
  --help`; trust them over memory. The JSON form and exit codes are in
  [the command line](https://getkeystile.github.io/keystile/reference/cli/).
- Vaults, credentials, services and agents are managed in the Web UI, the
  Web API or Terraform; there is no command for them.
- Do not run commands that need `KEYSTILE_TOKEN` (`keystile run-token create`,
  `list` and `revoke`): show them as commands the person types in their own
  terminal, where the API token stays with them.

## Checking a setup

Run `keystile doctor --json` with the same options as `keystile server` for
the server, and under `keystile run` for an agent. Go through each check with
`status` `fail` or `warn`, and apply its `fix` with the person. Exit code 3
means a check failed.

## Proposals

An agent that is refused at a host can propose the services and credentials
it needs; `keystile doctor` under `keystile run` shows whether the vault
takes them (`proposals`).

1. List what waits: the vault's Proposals tab, or
   `GET /api/v1/vaults/{vault}/proposals?status=pending`.
2. Have the person open the proposal in the Web UI. Read it with them: the
   changes to each service, the warnings, and what the agent wrote, which is
   not checked. Approving happens there only; there is no token for it.
3. The person enters each credential's value on that page, checks the box of
   each service with warnings, and approves or rejects it with a reason. For
   an OAuth slot, they check the hosts of both URLs, enter the client secret
   if asked, and connect at the provider; the redirect URL on the page must
   be registered there.
4. In a vault that Terraform manages, suggest `proposals_enabled = false`.

## Where things are

- The API token and the first vault, service and agent: [Getting started](https://getkeystile.github.io/keystile/start/getting-started/)
- Services, dummy values and hosts for Claude Code, Codex, gh, git, npm, pip: [Setting up agents](https://getkeystile.github.io/keystile/agents/)
- The host and header of a common API: "From a template" in the service form, or `GET /api/v1/catalog`. Check the header against its `docs_url`.
- Running the server: [Deploy keystile](https://getkeystile.github.io/keystile/deploy/)
- The Web API: [docs/openapi.yaml](https://github.com/getkeystile/keystile/blob/v0.2.0/docs/openapi.yaml)
