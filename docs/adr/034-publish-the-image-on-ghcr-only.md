# ADR 034: Publish the container image on ghcr.io only

- Status: Accepted
- Date: 2026-12-15

## Context

The release workflow pushed the image to ghcr.io and copied it to Docker Hub
as `getkeystile/keystile`. A Docker Hub organization needs a paid Team plan.

## Decision

Publish the image as `ghcr.io/getkeystile/keystile` only. ghcr.io is free for
public images, and the workflow pushes and attests there with `GITHUB_TOKEN`.

## Alternatives

- Docker Hub under a personal account: the image would not be under the project's name, and its token could push anywhere the account can.

## Consequences

- `docker pull getkeystile/keystile` does not work; the image is pulled with its full name on ghcr.io.
- No Docker Hub secrets or token to renew.
