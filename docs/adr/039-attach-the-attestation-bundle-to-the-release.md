# ADR 039: Attach the attestation's bundle to the release

- Status: Accepted
- Date: 2026-12-17

## Context

The archives were attested with GitHub's artifact attestations
([ADR 012](012-attest-images-with-github.md)), but the attestation lived
only on GitHub. OpenSSF Scorecard looks for provenance among a release's
files, and found none in v0.1.0.

## Decision

Copy the bundle of the release's one attestation once for each archive, as
`keystile_<version>_<os>_<arch>.intoto.jsonl`, and put them in the draft
release with the archives, before it is published and becomes immutable.

## Alternatives

- One bundle for the whole release: Scorecard takes it too, but which file goes with an archive is less plain.
- One attestation for each archive: three attestations, and the job would attest in a loop, for the same check.

## Consequences

- `gh attestation verify --bundle` checks an archive offline, with the file beside it.
- The three bundles are the same file; each names all the files of the release as subjects.
