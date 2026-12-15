# ADR 014: Promise a JSON form for the command line's results, with keystile's own exit codes

- Status: Accepted
- Date: 2026-12-10

## Context

Agents and scripts run `keystile`, and could only read text meant for people
and cmdliner's exit codes (123, 124, 125), which say nothing about the error
and collide with the exit status of the command that `keystile run` runs.

## Decision

`--json` prints `{"ok": true, "data"}` or `{"ok": false, "error": {code,
message, hint}}` on standard output, never asks on the terminal, and uses the
Web API's error codes where they fit. Exit codes are 0, 1 (a failure), 2 (the
command line or a missing input); `keystile run` keeps its command's status
and uses 125 to 127 for its own, as `env` does. The form is in
[the command line](https://getkeystile.github.io/keystile/reference/cli/), with the rules for changing it.

## Alternatives

- The Web API's flat `{"error", "message"}`: success and failure would not be told apart by one key.
- cmdliner's exit codes: they collide with the command's status in `keystile run`.
- A separate `--non-interactive`: `--json` already means nobody reads a prompt.

## Consequences

- The exit codes changed before the first release.
- Removing or renaming a key or a code is a breaking change.
