# ADR 011: Release the Terraform provider from a repository of its own

- Status: Accepted
- Date: 2026-12-04

## Context

The registries take providers from a repository named
`terraform-provider-<name>` whose releases are tagged `vX.Y.Z`, and in the
keystile repository `v*` tags belong to keystile.

## Decision

Release the provider from `getkeystile/terraform-provider-keystile`,
split off from `terraform-provider-keystile/`, which holds everything the
release needs.

## Consequences

- CI in the keystile repository checks the GoReleaser configuration and that `docs/` is generated.
- `LICENSE` is a copy of the root one, since a symlink would not survive the split.
- The provider's vulnerabilities are reported to the keystile repository ([SECURITY.md](../../SECURITY.md)).
