# ADR 032: Build the container image from the static binary

- Status: Accepted
- Date: 2026-12-15

## Context

The image held the closure of the Nix package (glibc, the OCaml libraries
and the C libraries), while the archives held the static binary
([ADR 020](020-release-static-binaries-built-with-nix.md)). Each needs the
licenses of what it holds, and two different sets meant two lists.

## Decision

Build the image from the Linux static binary of the archives, with only the
CA certificates and the licenses (`LICENSE`, `THIRD_PARTY_LICENSES`, and
`CA_CERTIFICATES` for the certificates) besides. One list of
licenses, made by the flake from the sources, covers both.

## Alternatives

- Keep the closure, and list its licenses too: glibc, and krb5 and curl through libpq, would join the list, and the image would keep more than keystile needs.

## Consequences

- The image job builds the static binary, which takes as long as the binary job.
- The image has no shell; in /nix/store only the binary, the CA certificates and the licenses.
