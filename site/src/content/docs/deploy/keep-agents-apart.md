---
title: Keep agents apart from the server
---

keystile keeps credentials away from agents only if agents cannot read what
the server can. Run agents as a different OS user from the server, or in
another container. An agent running as the server's user could read the
master password from the server's environment (`/proc/<pid>/environ`), from
the password file, or from memory, and could open `keystile.db` directly.
The [systemd unit](/keystile/deploy/systemd/) and the [container image](/keystile/deploy/containers/) run keystile as a user of its
own. `keystile run` starts the agent as the user who runs it, so if you
started the server by hand as that same user, the agent is not kept apart.
Do that only with agents that you would trust with the credentials anyway.

`keystile run` takes only a run token (`ks_run_...`), which can create, and
revoke, the sessions of one agent on one vault, and refuses API tokens,
since the agent can read whatever token `keystile run` was given
(see [Authentication and permissions](/keystile/how-it-works/authentication/#run-tokens)). For an agent under
another OS user:

1. As a member of the vault, create a run token for the agent and the
   vault, on the agent's page of the Web UI or with
   `keystile run-token create --name <name> --agent <agent> --vault <vault>`.
2. Put only that run token in the agent user's environment (for example, in
   a file readable only by that user), and start the agent as that user with
   `keystile run -- <command>`. Your API token, the master password
   and the server's files stay out of reach of that user.

For a tool that starts the agent itself, give that user only the output of
`keystile run --print-env --ca-file <file>` instead, with `<file>` where that
user can read it. keystile writes the CA certificate readable only by its
own user, so make the file readable (`chmod 644`; the certificate is not
secret). Without `--ca-file`, the variables point to a temporary file of
yours, and every TLS connection of that user's agent fails. The session
of `--print-env` lasts until it expires or is revoked.

A run token in the wrong hands can create sessions of that agent on that
vault until it is revoked. Revoking a session does not stop it, since it can
create another. Revoke the run token instead (on the agent's page, or
`keystile run-token revoke <id>`); that also revokes the active sessions it
created.
