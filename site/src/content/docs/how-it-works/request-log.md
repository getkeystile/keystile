---
title: Request log
---

The request log has a row for each request that the proxy handles with a
valid session or agent token, including the requests that it refuses. A
request without one gets 407 and no row. The Web UI shows the log on a vault's
**Log** tab.

## What a row holds

Credential values are never in the log.

| Field | What |
|---|---|
| `id`, `time` | The row. |
| `vault_id`, `agent_name`, `session_id` | Whose request it was. |
| `session_label` | The session's label, if it has one. |
| `agent_token_id`, `agent_token_name` | The [agent token](/keystile/how-it-works/authentication/#agent-tokens) that the request came with, in place of a session. |
| `method`, `scheme`, `host`, `port` | The request. |
| `path` | The path as the agent sent it, without the query. |
| `service_name` | The service that matched, or null. |
| `decision` | `injected` or `passthrough` when the upstream's response was passed on, `denied` when keystile refused the request and sent nothing upstream, or `error`. |
| `credential_keys` | The names of the credentials used. When it is empty, none was sent upstream. In an `error` row, the ones named may have reached it. |
| `status` | The status sent to the agent. |
| `upstream_status`, `error` | What the upstream answered, or what went wrong. Both, when a response [ended early](/keystile/how-it-works/proxy-flow/#messages-that-end-early) or the agent stopped reading it. |
| `duration_ms`, `request_bytes`, `response_bytes` | How long, and how much. |

The text that comes from the agent's request (`method`, `host`, `path`,
`error`, `session_label` and `service_name`) is kept as UTF-8 on both
databases. A byte that is not part of valid UTF-8, and a 0x00, is written
as `%XX`. PostgreSQL refuses such text, and a request must not stay out of
the log because of its bytes.

## Retention

By default, rows are kept for 7 days, and at most 10,000 rows for each
vault, whichever limit is reached first. An owner changes both under
**Settings** in the Web UI, or with `PATCH /api/v1/settings`. A background job
trims the log every 15 minutes.
