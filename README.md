<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/header-dark.png">
    <img src="docs/brand/header-light.png" alt="keystile: credential proxy for AI agents" width="640">
  </picture>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-5a43db" alt="License: MIT"></a>
  <a href="https://github.com/getkeystile/keystile/releases/latest"><img src="https://img.shields.io/github/v/release/getkeystile/keystile?color=5a43db" alt="Latest release"></a>
  <a href="https://registry.terraform.io/providers/getkeystile/keystile/latest"><img src="https://img.shields.io/github/v/release/getkeystile/terraform-provider-keystile?label=terraform%20provider&color=5a43db" alt="Terraform Provider version"></a>
  <a href="https://getkeystile.github.io/keystile/"><img src="https://img.shields.io/badge/docs-getkeystile.github.io-5a43db" alt="Documentation"></a>
  <br>
  <a href="https://github.com/getkeystile/keystile/actions/workflows/ci.yml?query=branch%3Amain"><img src="https://img.shields.io/github/actions/workflow/status/getkeystile/keystile/ci.yml?branch=main&label=CI" alt="CI"></a>
  <a href="https://coveralls.io/github/getkeystile/keystile?branch=main"><img src="https://coveralls.io/repos/github/getkeystile/keystile/badge.svg?branch=main" alt="Coverage"></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/getkeystile/keystile"><img src="https://api.scorecard.dev/projects/github.com/getkeystile/keystile/badge" alt="OpenSSF Scorecard"></a>
  <a href="https://www.bestpractices.dev/projects/18294"><img src="https://www.bestpractices.dev/projects/18294/badge" alt="OpenSSF Best Practices"></a>
  <a href="https://www.bestpractices.dev/projects/18294/baseline-1"><img src="https://www.bestpractices.dev/projects/18294/baseline" alt="OpenSSF Baseline"></a>
</p>

keystile keeps API keys out of your AI agents. An agent that holds a key can
leak it through a log, a prompt or a malicious package. With keystile, the
agent sends its HTTPS traffic through keystile's proxy and holds only a
short-lived session token. keystile adds the real credential on the way to
the API.

```sh
keystile init --email you@example.com   # asks for a master password and your Web UI password
keystile server                         # Web UI on http://127.0.0.1:14321, proxy on 127.0.0.1:14322
```

Then create a vault with a credential, a service and an agent, and run the
agent through keystile: [Getting started](https://getkeystile.github.io/keystile/start/getting-started/).

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/how-it-works-dark.svg">
  <img src="docs/images/how-it-works-light.svg" alt="The agent sends HTTPS through keystile's proxy with only a session token. keystile checks the session, matches a service of the vault, adds the decrypted credential and forwards the request to api.github.com. A host that no service names in a deny vault gets 403 and is logged. People add credentials and approve proposals in the Web UI.">
</picture>

- Credential values never reach the agent, the request log, the logs or
  Web API responses. They are encrypted at rest under a master password.
- A credential goes only to the hosts of the services that use it, and a
  placeholder is replaced only in the headers and query parameters that the
  service names, or in the body when a substitution asks for it. An upstream
  that echoes a credential back still shows it to the agent
  ([services](https://getkeystile.github.io/keystile/how-it-works/services/)).
- A host that no service names is refused, unless the vault's policy is
  `passthrough`: then the request goes on without credentials.
- Every request made with a valid session is logged, and removing an agent's
  access revokes its sessions ([proxy flow](https://getkeystile.github.io/keystile/how-it-works/proxy-flow/)).

## Highlights

- [A Web UI](https://getkeystile.github.io/keystile/how-it-works/web-ui/) in English and Japanese, light and dark, that works without JavaScript.
- A refused agent can send a [proposal](https://getkeystile.github.io/keystile/how-it-works/proposals/) for the service it needs, and a person approves it in the Web UI.
- [Agent skills](https://getkeystile.github.io/keystile/agents/skills/) for the agent behind keystile and for setting keystile up.
- [A Terraform and OpenTofu provider](terraform-provider-keystile/README.md) for vaults, credentials, services and agents.
- OAuth credentials whose access token keystile [refreshes](https://getkeystile.github.io/keystile/how-it-works/oauth-credentials/) before it expires.
- A [record of changes](https://getkeystile.github.io/keystile/how-it-works/record-of-changes/): who changed what, never a value.
- Login with [OpenID Connect](https://getkeystile.github.io/keystile/deploy/openid-connect/), and [roles](https://getkeystile.github.io/keystile/how-it-works/authentication/#users-and-roles) per instance and per vault.
- [SQLite or PostgreSQL](https://getkeystile.github.io/keystile/deploy/postgresql/), with [several servers](https://getkeystile.github.io/keystile/deploy/several-servers/) on one PostgreSQL database.
- `--json` on [every command](https://getkeystile.github.io/keystile/reference/cli/) but `server`, and `keystile doctor` to check a setup.

## Screenshots

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/log-dark.png">
  <img src="docs/images/log-light.png" alt="The request log of a vault in the Web UI: requests with a credential added, and hosts refused with 403">
</picture>

## Installation

```sh
curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sh
```

Homebrew, mise, aqua, single binaries, the container image and Nix are in
[Install keystile](https://getkeystile.github.io/keystile/start/install/).

## Documentation

The documents are on [the website](https://getkeystile.github.io/keystile/).

- [Why keystile?](https://getkeystile.github.io/keystile/start/why-keystile/): how it compares with giving an agent its keys, and when not to use it.
- [Getting started](https://getkeystile.github.io/keystile/start/getting-started/): the first vault, service and agent.
- [Setting up agents](https://getkeystile.github.io/keystile/agents/): Claude Code, Codex, gh, git, npm and pip.
- [Deployment](https://getkeystile.github.io/keystile/deploy/): running the server.
- [How keystile works](https://getkeystile.github.io/keystile/how-it-works/), and what it promises.
- [The command line](https://getkeystile.github.io/keystile/reference/cli/) for scripts and agents, the [Web API](docs/openapi.yaml), and [llms.txt](llms.txt) for LLMs.
- [Decisions](docs/adr/README.md), [Security](SECURITY.md) and [Contributing](CONTRIBUTING.md).

keystile is inspired by
[Infisical Agent Vault](https://github.com/Infisical/agent-vault).

## License

[MIT](LICENSE)
