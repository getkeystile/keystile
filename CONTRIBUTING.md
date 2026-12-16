# Contributing

How to build and test keystile is in [Development](#development) below.
The map of the repository and the rules for changing it are in
[AGENTS.md](AGENTS.md), and what reviewers check is in [REVIEW.md](REVIEW.md).
Report vulnerabilities as [SECURITY.md](SECURITY.md) says, not in a pull request.

## Development

The development environment comes from the Nix flake, which pins OCaml, the
OCaml libraries, ocamlformat and Go:

```sh
nix develop
dune build @install @runtest
dune fmt
```

The coverage of the tests, with bisect_ppx ([ADR 038](docs/adr/038-measure-coverage-with-bisect-ppx-and-coveralls.md)); CI reports it to Coveralls:

```sh
rm -rf _coverage && mkdir -p _coverage/data && export BISECT_FILE=$PWD/_coverage/data/bisect
dune runtest --instrument-with bisect_ppx --build-dir "$PWD/_coverage/build"
bisect-ppx-report summary --coverage-path _coverage/data --per-file
```

The Terraform provider; its acceptance tests run against a keystile server
given by `KEYSTILE_ENDPOINT` and `KEYSTILE_TOKEN`, with OpenTofu:

```sh
nix develop -c sh -c 'cd terraform-provider-keystile && go test ./...'
nix develop .#tfacc -c sh -c 'cd terraform-provider-keystile &&
  TF_ACC=1 TF_ACC_TERRAFORM_PATH=$(command -v tofu) \
  TF_ACC_PROVIDER_HOST=registry.opentofu.org go test ./internal/provider -run TestAcc'
```

The OAuth acceptance test serves a fake token endpoint on `127.0.0.1` with the
certificate and key in `KEYSTILE_ACC_OAUTH_CERT` and `KEYSTILE_ACC_OAUTH_KEY`,
and is skipped without them. The server must trust the certificate's CA
(`OCAML_EXTRA_CA_CERTS=ca.pem keystile server ...`) and run with
`--allow-private-upstream 127.0.0.1/32`.

Its pages for the registries, in `terraform-provider-keystile/docs/`, are
generated from the schema and `examples/`; generate them again after changing
either:

```sh
nix develop .#tfacc -c sh -c 'cd terraform-provider-keystile && ./scripts/docs.sh'
```

The website in `site/` (Astro and Starlight) holds the documents for users
and operators; GitHub Pages publishes it from `main`. Build it and look at it
locally with:

```sh
nix develop .#site -c sh -c 'cd site && npm ci && npm run build && npm run preview'
```

`nix flake check` builds keystile and runs the tests and the format check, as
CI does, and runs the tests again on PostgreSQL (`checks.<system>.postgres`).
To run them on a PostgreSQL server of your own (the devShell has
`postgresql`), give its database in `KEYSTILE_TEST_DATABASE_URL`, such as
`postgresql:///keystile_test?host=/tmp`; each test makes a schema there and
drops it afterwards. The opam file is generated from `dune-project`, for publishing to
opam.

On a pull request, `.github/workflows/ci.yml` runs the workflows whose files
it changes, and its check `Required` must pass before merging
([ADR 037](docs/adr/037-one-required-check-for-every-pull-request.md)).

[docs/dependencies.md](docs/dependencies.md) says how to update the
dependencies, [spec/README.md](spec/README.md) how to check the TLA+
specification of the proxy's rules, and [docs/release.md](docs/release.md)
how to release.

## Commit messages and pull request titles

The first line of a commit, and the title of a pull request, follow
[Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/):
`<type>[(<scope>)][!]: <summary>`, with the summary in English, in the
imperative, and short.

- type: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `build`, `ci`,
  `chore`, `style` or `revert`.
- scope (optional): the part you changed, such as `proxy`, `web`, `oidc`,
  `store`, `cli` or `provider`.
- `!` before the colon marks a change that breaks compatibility.

```text
feat(oidc): log in to the Web UI with an OpenID Connect provider
fix(proxy): refuse upstream hosts that TLS cannot check by name
feat(store)!: change the format of the database file
```

## Branch names

Branches follow [Conventional Branch](https://conventional-branch.github.io/):
`<type>/<short-description>`, in lowercase with hyphens, such as
`feat/oidc-login`, `fix/proxy-upstream-tls` or `docs/contributing`.
