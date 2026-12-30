# Contributing

keystile is written in OCaml, and its Terraform provider in Go. Everything
you need to build them comes from the Nix flake.

- Ask questions in [Discussions](https://github.com/getkeystile/keystile/discussions).
- Open an issue before a large change, so that we can agree on it first.
- Report vulnerabilities as [SECURITY.md](SECURITY.md) says, not in an issue
  or a pull request.

The map of the repository and the rules for changing it are in
[AGENTS.md](AGENTS.md). They are written for agents, and they apply to people
too. What reviewers check is in [REVIEW.md](REVIEW.md). CodeRabbit reviews a
pull request once, when it opens, by AGENTS.md and REVIEW.md, and skips
Dependabot's ([.coderabbit.yaml](.coderabbit.yaml)). How to build and test
keystile is in [Development](#development) below.

## Development

You need Nix with flakes enabled. The flake pins OCaml, the OCaml libraries,
ocamlformat and Go.

### Before you open a pull request

Run `nix build`. It builds keystile and runs all the tests and the format
check, as CI does:

```sh
nix build
```

If the format check fails, run `nix develop -c dune fmt` and commit the
changes. CI also runs the tests on PostgreSQL. To run those too, see
[Tests on PostgreSQL](#tests-on-postgresql).

A change to the Terraform provider passes its own checks too. They are in
[Terraform provider](#terraform-provider).

### While you work

`dune` in the development shell is faster than `nix build`:

```sh
nix develop
dune build @install @runtest
dune fmt
```

### Coverage

To measure the coverage of the tests with bisect_ppx
([ADR 038](docs/adr/038-measure-coverage-with-bisect-ppx-and-coveralls.md)),
run these in the development shell. CI reports it to Coveralls, with the
provider's Go coverage of the unit and acceptance tests
([ADR 041](docs/adr/041-send-the-go-coverage-to-coveralls-with-carryforward.md)):

```sh
rm -rf _coverage && mkdir -p _coverage/data && export BISECT_FILE=$PWD/_coverage/data/bisect
dune runtest --instrument-with bisect_ppx --build-dir "$PWD/_coverage/build"
bisect-ppx-report summary --coverage-path _coverage/data --per-file
```

### The C code

After a change to `lib/crypto/scrypt_stubs.c`, run its tests with
AddressSanitizer and UndefinedBehaviorSanitizer. CI does not:

```sh
nix develop -c sh -c 'DUNE_CACHE=disabled \
  NIX_CFLAGS_COMPILE="$NIX_CFLAGS_COMPILE -fsanitize=address,undefined -fno-sanitize-recover=all" \
  dune test --build-dir="$PWD/_build-sanitize" test/crypto'
```

### Terraform provider

Before a pull request that changes the provider, run its checks, as CI does.
`gofmt -l .` prints nothing:

```sh
cd terraform-provider-keystile
nix develop .#go -c gofmt -l .
nix develop .#go -c go mod tidy -diff
nix develop .#go -c go vet ./...
nix develop .#go -c go test ./...
```

`go test` runs the seeds of the fuzz tests (`Fuzz*` in `fuzz_test.go`). To
fuzz one of them for a while, name it; an input that fails is written to
`testdata/fuzz/` of its package, to keep as a regression test with the fix:

```sh
nix develop .#go -c go test -run='^$' -fuzz=FuzzServiceState -fuzztime=3m ./internal/provider
```

Its acceptance tests run against a keystile server given by
`KEYSTILE_ENDPOINT` and `KEYSTILE_TOKEN`, with OpenTofu:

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

The provider's pages for the registries, in `terraform-provider-keystile/docs/`, are
generated from the schema and `examples/`; generate them again after changing
either:

```sh
nix develop .#tfacc -c sh -c 'cd terraform-provider-keystile && ./scripts/docs.sh'
```

### Website

The website in `site/` (Astro and Starlight) holds the documents for users
and operators; GitHub Pages publishes it from `main`. Build it and look at it
locally with:

```sh
nix develop .#site -c sh -c 'cd site && npm ci && npm run build && npm run preview'
```

### Tests on PostgreSQL

`nix flake check` runs the tests again on PostgreSQL
(`checks.<system>.postgres`), as CI does. To run them on a PostgreSQL server of
your own, give its database in `KEYSTILE_TEST_DATABASE_URL`, such as
`postgresql:///keystile_test?host=/tmp`. The development shell has
`postgresql`. Each test makes a schema there and drops it afterwards.

### More

The opam file is generated from `dune-project`, for publishing to opam.

On a pull request, `.github/workflows/ci.yml` runs the workflows whose files
it changes, and its check `Required` must pass before merging
([ADR 037](docs/adr/037-one-required-check-for-every-pull-request.md)).
`.github/workflows/codeql.yml` runs CodeQL on the Go provider and the
workflows on every pull request, outside `Required`
([ADR 040](docs/adr/040-scan-go-and-the-workflows-with-codeql.md)).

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
