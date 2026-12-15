# ADR 002: Take the whole development environment from the Nix flake

- Status: Accepted
- Date: 2026-12-03

## Context

keystile is built from OCaml, its libraries, ocamlformat and Go, and checked
with TLC and OpenTofu.

## Decision

Everything comes from the Nix flake, pinned by `flake.lock`, and CI runs the
same flake.

## Alternatives

- An opam switch or mise: one more configuration to maintain next to the flake.

## Consequences

- Local and CI builds use the same versions.
- Where nixpkgs lags behind opam, the flake builds the newer version in an overlay.
- Dependabot does not update Nix flakes, so nixpkgs is updated by hand ([dependencies.md](../dependencies.md)).
