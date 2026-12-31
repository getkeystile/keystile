# Agent instructions

keystile is a credential-brokering proxy for AI agents, written in OCaml: the
agent holds a short-lived session token, and keystile adds the credentials
upstream. See [README.md](README.md) and
[How keystile works](site/src/content/docs/how-it-works/index.md).

## Map

| Path | What it is |
|---|---|
| [`bin/`](bin/main.ml) | The `keystile` command (cmdliner): `init`, `server`, `run`, `ca`, `migrate-db`, `run-token`, `doctor` (`doctor.ml`), `skills` (`skills.ml`); `output.ml` is the `--json` form of [the command line](site/src/content/docs/reference/cli.md). |
| [`install.sh`](install.sh) | The install script, attached to each release; `test/install/` tests it against a fake release. |
| [`scripts/`](scripts/) | `homebrew-formula.sh` writes the Homebrew formula of a release; `test/homebrew/` tests it. |
| [`llms.txt`](llms.txt) | The documents and skills for LLMs; a test in `test/docs/` checks its links, and that it lists every document of `docs/` and `skills/` and every page of each section of the site. |
| [`catalog/`](catalog/services.json) | The service templates of `GET /api/v1/catalog` and the service form, embedded by `catalog/dune`; `test/catalog/` checks each one. |
| [`skills/`](skills/) | The agent skills that `keystile skills add` writes, embedded by `skills/dune`; a new skill is added to its rule. |
| [`lib/core/`](lib/core/) | Domain types, host patterns, service matching, substitution, the decision for a request. No I/O. |
| [`lib/crypto/`](lib/crypto/) | Key derivation, the data key, AES-GCM, tokens, password hashes; `scrypt_stubs.c` calls OpenSSL's scrypt. |
| [`lib/store/`](lib/store/) | SQLite or PostgreSQL through caqti: migrations in `schema.ml`, queries in `store.ml`, the tables that `migrate-db` copies in `copy.ml`. |
| [`lib/ca/`](lib/ca/) | The CA, and issuing and caching leaf certificates. |
| [`lib/proxy/`](lib/proxy/) | The proxy listener and the forwarding of requests. |
| [`lib/http_client/`](lib/http_client/) | keystile's own HTTP requests, with a check of the addresses it connects to; `client_tls.ml` is the TLS of every connection that keystile opens. |
| [`lib/oidc/`](lib/oidc/) | Logging in with an OpenID Connect provider. |
| [`lib/oauth/`](lib/oauth/) | Refreshing OAuth credentials at their token endpoint. |
| [`lib/web/`](lib/web/) | Web API (`api.ml`) and Web UI (`ui.ml`, `i18n.ml`, `assets/`) on Dream. |
| [`lib/server/`](lib/server/) | `keystile server`: both listeners and the log trimming. |
| [`test/`](test/) | Tests, one directory per library; `fake_idp/` is a fake OpenID Connect provider, `fake_token_endpoint/` a fake OAuth token endpoint, `test_db/` opens the database of a test, `tls_peers/` makes TLS servers with short and long keys, `cli/` tests `keystile run`. |
| [`spec/`](spec/README.md) | The TLA+ specification of the proxy's rules, checked with TLC. |
| [`site/`](site/astro.config.mjs) | The website on GitHub Pages (Astro and Starlight): the documents for users and operators in `src/content/docs/`, How keystile works and the promises below in `how-it-works/`; `llms.txt` and `llms-full.txt` come from them. |
| [`docs/architecture.md`](docs/architecture.md) | For contributors: the Web API's rules, storage, the Terraform provider, the libraries and the development environment. |
| [`docs/openapi.yaml`](docs/openapi.yaml) | The Web API, written by hand. |
| [`docs/adr/`](docs/adr/README.md) | Why keystile is built the way it is. |
| [`docs/release.md`](docs/release.md), [`docs/dependencies.md`](docs/dependencies.md) | Releasing, updating dependencies. |
| [`terraform-provider-keystile/`](terraform-provider-keystile/AGENTS.md) | The Terraform and OpenTofu provider, in Go, with rules of its own. |

## Rules

Written elsewhere, not repeated here: building and testing in
[CONTRIBUTING.md](CONTRIBUTING.md#development), commit messages, pull request titles and
branch names in [CONTRIBUTING.md](CONTRIBUTING.md), a new decision as an ADR
from [the template](docs/adr/template.md) ([how](docs/adr/README.md)),
dependencies in [docs/dependencies.md](docs/dependencies.md).

- Before a change is done, `nix build` passes: it runs all the tests and the
  format check, as CI does
  ([CONTRIBUTING.md](CONTRIBUTING.md#before-you-open-a-pull-request)).
- A change to the Web API changes [docs/openapi.yaml](docs/openapi.yaml) too;
  a test fails when the routes and the spec disagree.
- A change in behavior changes the page of
  [How keystile works](site/src/content/docs/how-it-works/index.md) it belongs
  to, or [docs/architecture.md](docs/architecture.md) for the Web API's rules,
  storage and the provider, and a change to the proxy's rules changes
  [spec/](spec/README.md) too.
- A user-facing change is written in the page of `site/src/content/docs/` that
  it belongs to, in `README.md` too when it changes the highlights, the installation or
  the first steps, and in both the `en` and `ja` records in
  `lib/web/i18n.ml`.
- A page of the site keeps its URL: released binaries and skills link to it.
  A page that moves leaves its old URL in `redirects` of
  `site/astro.config.mjs`.
- AI attribution is allowed: commits may have a `Co-Authored-By` line for an
  AI, and pull requests a "Generated with" note.

Promises that a change must keep:

- Credential values never reach the agent, the request log, the record of changes, the logs, error messages or API responses ([request log](site/src/content/docs/how-it-works/request-log.md), [Web API](docs/architecture.md#web-api)).
- A change is saved only if the token, UI session or password it came with, and the role it needs, still hold in the transaction that writes it ([users and roles](site/src/content/docs/how-it-works/authentication.md#users-and-roles)).
- Every write of the store records itself in the same transaction, and a test checks that every route that writes leaves a record ([record of changes](site/src/content/docs/how-it-works/record-of-changes.md)).
- Secrets at rest are encrypted with the data key, and tokens are stored only as SHA-256 hashes and shown once ([encryption](site/src/content/docs/how-it-works/encryption.md)).
- Placeholders are replaced only in the headers and query parameters a service names, and in the body only when a substitution has `body` in `in`; anywhere else in the path, the query or the headers the request is refused ([services](site/src/content/docs/how-it-works/services.md)).
- The most specific service wins, a disabled one answers 403 without falling back, and a service without a port, or with 443, matches HTTPS on 443 only ([services](site/src/content/docs/how-it-works/services.md)).
- Upstream TLS is checked against the system trust store and the host name, with no RSA or Diffie-Hellman key under 2048 bits, and private, loopback and metadata addresses are refused ([proxy flow](site/src/content/docs/how-it-works/proxy-flow.md)).
- The session is checked on every request, and removing an agent's access revokes its sessions and run tokens there, as removing a user from a vault (or deleting the user) revokes those the user made there ([proxy flow](site/src/content/docs/how-it-works/proxy-flow.md), [data model](site/src/content/docs/how-it-works/data-model.md)).
- A proposal never takes a credential value, only an agent's session token sends one, and it is approved only in the Web UI, with no approval token; approving checks the page's version and every service again in one transaction ([proposals](site/src/content/docs/how-it-works/proposals.md)).
- A run token only creates and revokes its own agent's sessions on its own vault; `keystile run` refuses API tokens ([run tokens](site/src/content/docs/how-it-works/authentication.md#run-tokens)).
- OpenID Connect never matches users by email, creates them only with `--oidc-create-users` and its claim, as `no-access`, codes and tokens are not logged, and a link URL works only while the owner who made it is one ([OpenID Connect](site/src/content/docs/how-it-works/authentication.md#openid-connect)).
- Migrations in `lib/store/schema.ml` are only added, never edited ([storage](docs/architecture.md#storage)).
- Every UI page works without JavaScript, and nothing is loaded from a CDN ([Web UI](site/src/content/docs/how-it-works/web-ui.md)).
