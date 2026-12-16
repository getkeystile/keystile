---
title: When an agent is refused
---

A refused request often looks like a network failure to the agent (see
[When keystile refuses a request](/keystile/agents/refused-requests/) for what each client
shows). Look in the vault's Log tab in the UI (or
`GET /api/v1/vaults/{vault}/logs`): the refusal is there, with the host and
the reason. Then add a service for the host, or set the policy to
`passthrough` to let requests to other hosts through unchanged.

When nothing gets through, run `keystile doctor` in the agent's place (under
`keystile run`): it checks the proxy variables, the proxy, the session and
the CA.
