# ADR 040: Scan the Go provider and the workflows with CodeQL

- Status: Accepted
- Date: 2026-12-17

## Context

OpenSSF Scorecard's SAST check gave 0: no merged pull request had a code
scanning check on its head. CodeQL reads Go and GitHub Actions workflows, not
OCaml, and is free for a public repository.

## Decision

`.github/workflows/codeql.yml` runs CodeQL on the Terraform provider (Go) and
on the workflows, on every pull request to main without paths, on main and
weekly. It finds unsafe patterns in the workflows too. It stays outside
`Required` ([ADR 037](037-one-required-check-for-every-pull-request.md)).

## Alternatives

- No SAST: Scorecard's SAST stays at 0, and the workflows go unchecked.
- CodeQL's default setup: configured outside the repository, and it would scan the site's JavaScript too.

## Consequences

- The OCaml code, most of keystile, is not scanned.
- A pull request that changes only documents runs CodeQL too, for Scorecard to count it.
