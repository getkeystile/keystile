# ADR 003: Specify the proxy's rules in TLA+

- Status: Accepted
- Date: 2026-12-03

## Context

The risks of the proxy are in how concurrent actions interleave: an owner
revokes a session, removes a grant, deletes a service or changes the policy
while requests are in flight.

## Decision

Write the rules in TLA+ before the proxy, and check them with TLC in CI
([spec/](../../spec/README.md)).

## Alternatives

- Alloy: suits the static relations but expresses interleavings less directly.
- P and Promela: target message-passing protocols.
- Event-B, and proof assistants such as Lean: cost much more for this size, and stay disconnected from the OCaml code.
- Dafny: does not produce OCaml.
- Quint: the same model as TLA+, but needs Apalache for exhaustive checking.

## Consequences

- The model settled that a disabled service refuses the request instead of falling back to a less specific one.
- The specification is separate from the code; `keystile.core` is tested with QCheck, and Gospel with Ortac may be used for it later.
