# Agent instructions

keystile is a credential-brokering proxy for AI agents, written in OCaml: the
agent holds a short-lived session token, and keystile adds the credentials
upstream. See [README.md](README.md) and
[docs/architecture.md](docs/architecture.md).

## Map

| Path | What it is |
|---|---|
| [`bin/`](bin/main.ml) | The `keystile` command (cmdliner): `init`, `server`, `run`, `ca`, `migrate-db`, `run-token`, `doctor` (`doctor.ml`), `skills` (`skills.ml`); `output.ml` is the `--json` form of [docs/cli.md](docs/cli.md). |
| [`install.sh`](install.sh) | The install script, attached to each release; `test/install/` tests it against a fake release. |
| [`scripts/`](scripts/) | `homebrew-formula.sh` writes the Homebrew formula of a release; `test/homebrew/` tests it. |
| [`llms.txt`](llms.txt) | The documents and skills for LLMs; a test in `test/docs/` checks its links and that every document is listed. |
| [`catalog/`](catalog/services.json) | The service templates of `GET /api/v1/catalog` and the service form, embedded by `catalog/dune`; `test/catalog/` checks each one. |
| [`skills/`](skills/) | The agent skills that `keystile skills add` writes, embedded by `skills/dune`; a new skill is added to its rule. |
| [`lib/core/`](lib/core/) | Domain types, host patterns, service matching, substitution, the decision for a request. No I/O. |
| [`lib/crypto/`](lib/crypto/) | Key derivation, the data key, AES-GCM, tokens, password hashes. |
| [`lib/store/`](lib/store/) | SQLite or PostgreSQL through caqti: migrations in `schema.ml`, queries in `store.ml`, the tables that `migrate-db` copies in `copy.ml`. |
| [`lib/ca/`](lib/ca/) | The CA, and issuing and caching leaf certificates. |
| [`lib/proxy/`](lib/proxy/) | The proxy listener and the forwarding of requests. |
| [`lib/http_client/`](lib/http_client/) | keystile's own HTTP requests, with a check of the addresses it connects to. |
| [`lib/oidc/`](lib/oidc/) | Logging in with an OpenID Connect provider. |
| [`lib/oauth/`](lib/oauth/) | Refreshing OAuth credentials at their token endpoint. |
| [`lib/web/`](lib/web/) | Web API (`api.ml`) and Web UI (`ui.ml`, `i18n.ml`, `assets/`) on Dream. |
| [`lib/server/`](lib/server/) | `keystile server`: both listeners and the log trimming. |
| [`test/`](test/) | Tests, one directory per library; `fake_idp/` is a fake OpenID Connect provider, `fake_token_endpoint/` a fake OAuth token endpoint, `test_db/` opens the database of a test, `cli/` tests `keystile run`. |
| [`spec/`](spec/README.md) | The TLA+ specification of the proxy's rules, checked with TLC. |
| [`docs/architecture.md`](docs/architecture.md) | How keystile works, and the promises below. |
| [`docs/openapi.yaml`](docs/openapi.yaml) | The Web API, written by hand. |
| [`docs/adr/`](docs/adr/README.md) | Why keystile is built the way it is. |
| [`docs/getting-started.md`](docs/getting-started.md), [`docs/deployment.md`](docs/deployment.md), [`docs/agents.md`](docs/agents.md), [`docs/release.md`](docs/release.md), [`docs/dependencies.md`](docs/dependencies.md) | The first vault, service and agent, running it, setting up agents, releasing, updating dependencies. |
| [`terraform-provider-keystile/`](terraform-provider-keystile/AGENTS.md) | The Terraform and OpenTofu provider, in Go, with rules of its own. |

## Rules

Written elsewhere, not repeated here: building and testing in
[CONTRIBUTING.md](CONTRIBUTING.md#development), commit messages, pull request titles and
branch names in [CONTRIBUTING.md](CONTRIBUTING.md), a new decision as an ADR
from [the template](docs/adr/template.md) ([how](docs/adr/README.md)),
dependencies in [docs/dependencies.md](docs/dependencies.md).

- Before a change is done, `nix build` passes (all the tests and the format
  check) and `dune fmt` leaves no changes.
- A change to the Web API changes [docs/openapi.yaml](docs/openapi.yaml) too;
  a test fails when the routes and the spec disagree.
- A change in behavior changes [docs/architecture.md](docs/architecture.md),
  and a change to the proxy's rules changes [spec/](spec/README.md) too.
- A user-facing change is written in the document of `docs/` that it belongs
  to, in `README.md` too when it changes the highlights, the installation or
  the first steps, and in both the `en` and `ja` records in
  `lib/web/i18n.ml`.
- AI attribution is allowed: commits may have a `Co-Authored-By` line for an
  AI, and pull requests a "Generated with" note.

Promises that a change must keep:

- Credential values never reach the agent, the request log, the record of changes, the logs, error messages or API responses ([request log](docs/architecture.md#request-log), [Web API](docs/architecture.md#web-api)).
- Every write of the store records itself in the same transaction, and a test checks that every route that writes leaves a record ([record of changes](docs/architecture.md#record-of-changes)).
- Secrets at rest are encrypted with the data key, and tokens are stored only as SHA-256 hashes and shown once ([encryption](docs/architecture.md#encryption-and-keys)).
- Placeholders are replaced only in the headers and query parameters a service names, and in the body only when a substitution has `body` in `in`; anywhere else in the path, the query or the headers the request is refused ([services](docs/architecture.md#services)).
- The most specific service wins, a disabled one answers 403 without falling back, and a service without a port matches HTTPS on 443 only ([services](docs/architecture.md#services)).
- Upstream TLS is checked against the system trust store and the host name, and private, loopback and metadata addresses are refused ([proxy flow](docs/architecture.md#proxy-flow)).
- The session is checked on every request, and removing an agent's access revokes its sessions and run tokens there, as removing a user from a vault (or deleting the user) revokes those the user made there ([proxy flow](docs/architecture.md#proxy-flow), [data model](docs/architecture.md#data-model)).
- A proposal never takes a credential value, only an agent's session token sends one, and it is approved only in the Web UI, with no approval token; approving checks the page's version and every service again in one transaction ([proposals](docs/architecture.md#proposals)).
- A run token only creates and revokes its own agent's sessions on its own vault; `keystile run` refuses API tokens ([run tokens](docs/architecture.md#run-tokens)).
- OpenID Connect never creates users or matches them by email, and codes and tokens are not logged ([OpenID Connect](docs/architecture.md#openid-connect)).
- Migrations in `lib/store/schema.ml` are only added, never edited ([storage](docs/architecture.md#storage)).
- Every UI page works without JavaScript, and nothing is loaded from a CDN ([Web UI](docs/architecture.md#web-ui)).
