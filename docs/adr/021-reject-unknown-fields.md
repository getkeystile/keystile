# ADR 021: Refuse unknown fields in the Web API's JSON bodies

- Status: Accepted
- Date: 2026-12-11

## Context

The Web API read the keys it knew from a JSON body and dropped the rest, so a
misspelled field was ignored without a word. A field added later to narrow
access, sent to an older server, would be dropped the same way. Refusing them
after the first release would break clients that send extra keys.

## Decision

Before v0.1.0, every route lists the keys it reads, and a body with any other
key, at the top or in a nested object, is refused with 422 (`invalid`,
`unknown field: <key>`); so is a key given twice, whose first value would
otherwise be dropped. The schemas in [openapi.yaml](../openapi.yaml) say
`additionalProperties: false`.

## Alternatives

- Drop unknown keys, as before: a client cannot tell that the server ignored what it asked for.
- Drop them, but warn in the response or the log: clients do not read warnings, and the request still succeeds.

## Consequences

- A new field is an API change that clients can detect: an older server refuses it instead of ignoring it.
- Clients must send only the documented keys; the command line and the Terraform provider do.
