# ADR 015: Keep the agent skills in the repository, and ship them in the binary

- Status: Accepted
- Date: 2026-12-10

## Context

Agents that run behind keystile, or help set it up, act better with written
rules: never to read credentials, not to get around the proxy, what a 403
means. Skills (`SKILL.md`) carry such rules, and they must match the version
of keystile that the agent drives.

## Decision

Two skills live in `skills/`: `keystile-agent` and `keystile-setup`, kept
apart so that the agent behind the proxy is not told how keystile is set up.
`skills/dune` embeds them in the binary, as htmx is, and `keystile skills
add` writes them into a project with its version and a hash. A skill that a
person changed is kept unless `--force` is given. `npx skills add` reads the
same directory.

## Alternatives

- Fetching the skills from GitHub: needs the network, and may not match the binary.
- One skill for both: the agent behind the proxy would read how to change its access.
- Always overwriting: it would drop rules that a project added.

## Consequences

- The skills list no commands, so `--help` stays the reference and they age slowly.
- A changed skill stays old until its owner merges or passes `--force`.
