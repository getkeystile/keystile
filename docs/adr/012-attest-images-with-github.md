# ADR 012: Attest the container images with GitHub, not cosign

- Status: Accepted
- Date: 2026-12-04

## Context

The release workflow pushes keystile's container image to ghcr.io with tools
from the pinned nixpkgs, and signs it.

## Decision

Attest the image's provenance with GitHub's artifact attestations.

## Alternatives

- cosign: cosign 3.1.3 in nixpkgs had advisories fixed only in 3.1.6.

## Consequences

- An image is checked with `gh attestation verify`.
- On GitHub Free, Pro and Team, attestations work only in public repositories, so the repository is made public before the first tag ([release.md](../release.md#the-public-repository)).
