---
title: Giving the server the master password
---

In order of preference:

1. A file readable only by keystile, with `--master-password-file`. With
   systemd, use a credential ([systemd](/keystile/deploy/systemd/)), so that the file lives in memory.
2. `KEYSTILE_MASTER_PASSWORD`, which keystile removes from its environment
   after reading it.
3. Standard input (`--password-stdin`) or a prompt, for a server started by
   hand.

A wrong master password stops the server.

The server reads the master password only when it starts. After changing it
under Settings in the UI, also change it in the file, the systemd credential,
the container secret or the variable that gives it to the server. Otherwise
the next start, perhaps weeks later, stops with
`keystile: wrong master password`, and every agent stops with it. Backups
taken before the change still need the old master password.
