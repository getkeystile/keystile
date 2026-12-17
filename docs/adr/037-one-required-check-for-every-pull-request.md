# ADR 037: Require one check, from a workflow that calls the others

- Status: Accepted
- Date: 2026-12-16

## Context

Main's ruleset needs a check that every pull request gets, but each workflow
ran only when its paths changed, so requiring one would block the pull
requests that do not run it.

## Decision

`ci.yml` runs on every pull request and push to main, matches the changed
files against each workflow's paths, calls those workflows with
`workflow_call`, and ends with the job `Required`, which passes only when each
of them passed or was skipped. The ruleset requires `Required`.

## Alternatives

- A path filter action, such as dorny/paths-filter: a third-party action for what `git diff` and `case` do.
- A job that waits for the other workflows' checks: it polls, and needs its own list of which workflows to expect.
- No paths: every pull request would build the static Linux release, for up to 150 minutes.

## Consequences

- The paths live in `ci.yml`; the called workflows have no `pull_request` or `push` trigger, and Release keeps its own for tags and by hand.
- `ci.yml` grants Release and Site the most their jobs ask for; the jobs that write run only on tags or on main.
- A change to `ci.yml`, `flake.nix` or `flake.lock` runs every workflow.
