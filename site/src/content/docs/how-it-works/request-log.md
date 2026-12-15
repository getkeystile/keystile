---
title: Request log
---

A row for each request that the proxy handles with a valid session, including
denied ones (a request without one gets 407 and no row):

`id`, `time`, `vault_id`, `agent_name`, `session_id`, `session_label` (the
session's label, if it has one), `method`, `scheme`,
`host`, `port`, `path` (as the agent sent it, without
the query), `service_name` (null when nothing matched), `decision`
(`injected`, `passthrough`, `denied`, `error`), `credential_keys` (names of
the credentials used, never values), `status` (sent to the agent),
`upstream_status`, `error`, `duration_ms`, `request_bytes`,
`response_bytes`.

The text that comes from the agent's request (`method`, `host`, `path`,
`error`, `session_label`, `service_name`) is kept as UTF-8 on both
databases: a byte that is not part of valid UTF-8, and a 0x00, is written as
`%XX`. PostgreSQL refuses such text, and a request must not stay out of the
log because of its bytes.

Retention: 7 days and 10,000 rows per vault by default, whichever is reached
first, set in the settings. A background job trims the table every 15
minutes.
