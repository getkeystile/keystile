# ADR 049: Monitor the runners' network with Harden-Runner

- Status: Accepted
- Date: 2026-12-18

## Context

The workflows run actions, Nix packages and npm and Go modules of others, in jobs that hold release secrets and can sign attestations. Pinning them ([dependencies](../dependencies.md)) does not show when one of them is compromised and sends a token out.

## Decision

The first step of every job that has a runner is [StepSecurity's Harden-Runner](https://github.com/step-security/harden-runner), with `egress-policy: audit`: it records the destinations the job connects to, and stops only those on StepSecurity's list of known malicious ones. No GitHub App, account, secret or permission is added. A job moves to `block` with a list of allowed destinations, in a pull request of its own, once its destinations are known from runs of every kind it has; for the jobs that run only on a tag or a published release, that is after the next release. macOS has no `block`.

What StepSecurity gets, in the United States ([its documentation](https://docs.stepsecurity.io/github-actions/harden-runner)): the domains, addresses and ports contacted, the program behind each, and the repository, workflow, job, commit and runner; process arguments and the names of written files are listed too, for the paid tier. It says that it does not collect file contents, secret values or the values of environment variables. This repository and its logs are public, and so is the page of each run, which the job's summary links to: anyone can read it without signing in. How long it is kept is not documented.

Since 2026-12-18, the Linux jobs of `ci.yml` (with the workflows it calls), CodeQL and Scorecard use `block`, each with only the destinations its runs reached, and Go's module proxy where Go modules are downloaded; GitHub's own endpoints are allowed by the agent. The site's build turns off Astro's telemetry instead of allowing it.
Since 2026-12-27, Release's Linux `image` and `binary` use `block` on pull requests, main and tags, with one list each, and Release's `manifest` and `release` and Homebrew's `tap` use it too. Their lists come from the runs of 0.2.1, from a run on main that built without the Cachix cache and pushed to it, and from the code of the actions. An update of nixpkgs builds without the cache on its pull request first, with the list that main and the tag use. No pull request runs `manifest`, `release` or `tap`: a destination missing from their lists shows only at a release ([what to do then](../release.md#when-harden-runner-blocks-a-release)).
These stay in `audit`: the macOS binary, and the provider's release, until the insights of its next release show its destinations.

## Alternatives

- `block` from the start: the release jobs run in full only on a tag, so a guessed list would break a release.
- `disable-sudo`: installing Nix needs sudo.
- No monitoring: a compromised action would be found only when someone else reports it.

## Consequences

- One more third party runs as root in every job, with parts that are not open source: the macOS agent, and a library of the Linux one.
- When StepSecurity cannot be reached, or past the free 13,000 runs a week, the jobs go on without the protection.
- To remove it, delete the step from each job; nothing else depends on it.
