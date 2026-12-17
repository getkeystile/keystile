# Review instructions

keystile keeps credentials away from AI agents, so a bug can leak a secret.
Report every real problem, and only real problems.

## Read first

Read [AGENTS.md](AGENTS.md), and for each changed file the nearest
`AGENTS.md` in its directory or a parent (such as
[terraform-provider-keystile/AGENTS.md](terraform-provider-keystile/AGENTS.md)).
A broken rule or promise there is a finding.

## Always check

- Credential values: none reaches the agent, the request log, the logs, an error message or an API response ([request log](site/src/content/docs/how-it-works/request-log.md), [encryption](site/src/content/docs/how-it-works/encryption.md)).
- The proxy: matching and substitution, the upstream host and address checks, and TLS checked against the host name ([services](site/src/content/docs/how-it-works/services.md), [proxy flow](site/src/content/docs/how-it-works/proxy-flow.md)).
- Authentication: who may call each route, UI sessions, CSRF, API tokens, run tokens and proxy sessions, and their revocation ([authentication](site/src/content/docs/how-it-works/authentication.md)).
- OpenID Connect: the checks of state, nonce and ID tokens, and that identities link only to existing users ([OpenID Connect](site/src/content/docs/how-it-works/authentication.md#openid-connect)).
- Migrations: new ones are added at the end of `lib/store/schema.ml`, and none is edited ([storage](docs/architecture.md#storage)).
- The Web API: routes and [docs/openapi.yaml](docs/openapi.yaml) agree, and the provider's client follows ([Web API](docs/architecture.md#web-api)).
- Documentation: user-facing changes are in the page of the site (`site/src/content/docs/`) they belong to, in `README.md` (English only) too when they change its highlights, installation or first steps, and in the UI's text in English and Japanese, and the pages of [How keystile works](site/src/content/docs/how-it-works/index.md) and [docs/architecture.md](docs/architecture.md) match the code.
- Tests: a fix comes with a test that fails on the code before it, and new functionality comes with tests of it.

## Report

- Name `file:line` and the input or situation that goes wrong.
- A bug that was there before the change is reported as pre-existing.
- Do not report differences of taste, "consider" suggestions, or worries
  without a concrete case, nor what CI already checks (formatting, `go vet`).
