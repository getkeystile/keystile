# ADR 020: Release static binaries built with Nix

- Status: Accepted
- Date: 2026-12-11

## Context

keystile was available only with Nix and as a container image, since Nix
builds refer to `/nix/store`. People without either could not install the
command line, which agents and owners run on their own machines.

## Decision

Build `keystile` with Nix, with OpenSSL, GMP, SQLite and libev linked
statically (on Linux with musl), and attach it to a draft GitHub release as
`keystile_<version>_<os>_<arch>.tar.gz` with `checksums.txt` and GitHub's
attestations. The install script, the Homebrew tap and mise or aqua take
these files; the pinned nixpkgs stays the one source of every dependency.

## Alternatives

- opam or Alpine builds outside Nix: a second set of dependency versions to keep and check.
- macOS on Intel: nixpkgs stopped building for `x86_64-darwin` in 26.11, and GitHub's Intel runners end in 2027.
- Leaving out OpenSSL: Dream's HTTP server needs it, so it would stay linked.

## Consequences

- An OpenSSL fix in nixpkgs reaches users only with a new keystile release.
- The binaries need macOS 14 or later on Apple silicon, or Linux on amd64 or arm64.
- Nothing of the static Linux build is in cache.nixos.org, so a release builds OCaml and its libraries.
