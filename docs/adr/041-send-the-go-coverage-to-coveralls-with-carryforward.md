# ADR 041: Send the provider's Go coverage to Coveralls too, with carryforward

- Status: Accepted
- Date: 2026-12-17

## Context

Only the OCaml coverage went to Coveralls
([ADR 038](038-measure-coverage-with-bisect-ppx-and-coveralls.md)); the
provider's Go coverage stayed in its job's summary, because the two
workflows run on different paths and one build would often lack half.

## Decision

Each workflow sends one job of a parallel build with `coverallsapp/github-action`
and `GITHUB_TOKEN`, flagged `ocaml` (bisect_ppx's Coveralls JSON) or `go`
(one `cover.out` of the unit and acceptance tests, with `-coverpkg=./...`);
a job in `ci.yml` closes the build once, with `carryforward` of both flags,
so a flag whose workflow did not run keeps its last value.

## Alternatives

- `bisect-ppx-report send-to Coveralls`: it cannot name a flag.
- Run both workflows on every change: the provider's acceptance tests take minutes, for a number.

## Consequences

- The badge shows OCaml and Go together; each flag's coverage is shown apart.
- A run that sends nothing opens no build; one where a workflow failed leaves its build open.
- The coverage reporter is downloaded in CI, its version pinned and its checksum checked by the action.
