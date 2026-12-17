# ADR 038: Measure the OCaml tests' coverage with bisect_ppx from nixpkgs, and report it to Coveralls

- Status: Accepted
- Date: 2026-12-16

## Context

keystile did not measure coverage. bisect_ppx is the OCaml tool for it, but
its release on opam needs ppxlib < 0.36 and does not build with OCaml 5.5;
the nixpkgs that flake.lock pins carries the upstream fixes for newer ppxlib.

## Decision

Take bisect_ppx from the flake's dev shells (`coverage` for CI), instrument
the libraries and the executable with `instrumentation`, and in CI run the
tests instrumented and send them with `bisect-ppx-report send-to Coveralls`
and `GITHUB_TOKEN`, on pull requests and on main.

## Alternatives

- bisect_ppx from opam: it does not build with OCaml 5.5.
- The fork bisect_ppx_ng: one more source to build in the flake, while nixpkgs already has a working bisect_ppx.
- Codecov: needs a token in the repository's secrets; Coveralls takes `GITHUB_TOKEN`.

## Consequences

- Only an instrumented build (`--instrument-with bisect_ppx`) changes; `nix build`, the static binaries and the image do not.
- The provider's Go coverage went to its job's summary only, as the two workflows run on different paths; it goes to Coveralls too since [ADR 041](041-send-the-go-coverage-to-coveralls-with-carryforward.md).
- The coverage is of the tests on SQLite; the PostgreSQL run is not measured.
