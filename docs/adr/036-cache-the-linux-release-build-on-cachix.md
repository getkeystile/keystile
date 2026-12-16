# ADR 036: Cache the Linux release build on Cachix

- Status: Accepted
- Date: 2026-12-16

## Context

The static Linux build uses musl, and cache.nixos.org has little of it, so
each Linux job of the Release workflow built OCaml, its libraries and much
of musl's toolchain from source: 80 to 90 minutes, against 2.5 on macOS.

## Decision

Read the Release workflow's Nix builds from the public Cachix cache
`getkeystile` (the free plan for open source), and write to it only from
runs on main and on tags; pull requests read it.

## Alternatives

- GitHub Actions' cache: entries unused for 7 days are removed, so releases weeks apart would miss it.
- A runner of our own: pull requests from forks would run code on it.
- Building less alone: the OCaml compiler and about 160 libraries stay to build.

## Consequences

- A release builds keystile itself: keystile and the paths whose closures hold it are not written. The push to main that changes the build fills the cache first.
- The cache holds 5 GB and removes what is used least recently; a run on main writes it again.
- The build depends on one more outside service, and its token is a repository secret.
