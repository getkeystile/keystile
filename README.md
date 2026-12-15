<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/header-dark.png">
    <img src="docs/brand/header-light.png" alt="keystile: credential proxy for AI agents" width="640">
  </picture>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-5a43db" alt="License: MIT"></a>
  <a href="https://github.com/getkeystile/keystile/releases/latest"><img src="https://img.shields.io/github/v/release/getkeystile/keystile?color=5a43db" alt="Latest release"></a>
</p>

keystile is a credential-brokering proxy for AI agents, written in OCaml.
The agent holds only a short-lived session token: keystile adds the
credentials on the way to the API, so the agent never has them.

```sh
keystile init --email you@example.com   # asks for the master and owner passwords
keystile server                         # Web UI and API on :14321, proxy on :14322
KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- curl https://api.github.com/user
```

The third line needs a vault, a service for `api.github.com` and an agent
with a run token in `RUN_TOKEN`: [Getting started](docs/getting-started.md).

## How it works

```mermaid
flowchart TB
  agent["Agent<br/>session token only"]
  ks["keystile<br/>TLS with its own CA"]
  api["api.github.com"]
  refused["403, logged"]
  agent -- "HTTPS_PROXY" --> ks
  ks -- "adds credential" --> api
  ks -. "no service,<br/>deny vault" .-> refused
  refused ~~~ api
```

- Credential values never reach the agent, the request log, the logs or
  Web API responses. They are encrypted at rest under a master password.
- A credential goes only to the hosts of the services that use it, and a
  placeholder is replaced only in the headers and query parameters that the
  service names, or in the body when a substitution asks for it. An upstream
  that echoes a credential back still shows it to the agent
  ([services](docs/architecture.md#services)).
- A host that no service names is refused, unless the vault's policy is
  `passthrough`: then the request goes on without credentials.
- Every request made with a valid session is logged, and removing an agent's
  access revokes its sessions ([proxy flow](docs/architecture.md#proxy-flow)).

## Highlights

- [A Web UI](docs/architecture.md#web-ui) in English and Japanese, light and dark, that works without JavaScript.
- A refused agent can send a [proposal](docs/architecture.md#proposals) for the service it needs, and a person approves it in the Web UI.
- [Agent skills](docs/agents.md#agent-skills) for the agent behind keystile and for setting keystile up.
- [A Terraform and OpenTofu provider](terraform-provider-keystile/README.md) for vaults, credentials, services and agents.
- OAuth credentials whose access token keystile [refreshes](docs/architecture.md#oauth-credentials) before it expires.
- A [record of changes](docs/architecture.md#record-of-changes): who changed what, never a value.
- Login with [OpenID Connect](docs/deployment.md#log-in-with-an-openid-connect-provider), and [roles](docs/architecture.md#users-and-roles) per instance and per vault.
- [SQLite or PostgreSQL](docs/deployment.md#postgresql), with [several servers](docs/deployment.md#several-servers) on one PostgreSQL database.
- `--json` on [every command](docs/cli.md) but `server`, and `keystile doctor` to check a setup.

## Screenshots

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/log-dark.png">
  <img src="docs/images/log-light.png" alt="The request log of a vault in the Web UI: requests with a credential added, and hosts refused with 403">
</picture>

## Installation

```sh
curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sh
```

Homebrew, mise, single binaries, the container image and Nix are in
[Getting keystile](docs/deployment.md#getting-keystile).

## Documentation

- [Getting started](docs/getting-started.md): the first vault, service and agent.
- [Setting up agents](docs/agents.md): Claude Code, Codex, gh, git, npm and pip.
- [Deployment](docs/deployment.md): running the server.
- [Architecture](docs/architecture.md): how keystile works, and what it promises.
- [The command line](docs/cli.md) for scripts and agents, the [Web API](docs/openapi.yaml), and [llms.txt](llms.txt) for LLMs.
- [Decisions](docs/adr/README.md), [Security](SECURITY.md) and [Contributing](CONTRIBUTING.md).

keystile is inspired by
[Infisical Agent Vault](https://github.com/Infisical/agent-vault).

## License

[MIT](LICENSE)
