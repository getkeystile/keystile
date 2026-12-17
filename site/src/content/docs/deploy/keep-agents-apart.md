---
title: Keep agents apart from the server
---

keystile keeps credentials away from agents only if agents cannot read what
the server can. This page shows how to run an agent as another OS user, with
a run token as its only secret.

## Why another user

An agent that runs as the server's user can read the master password. It is
in the server's environment (`/proc/<pid>/environ`), in the password file
and in memory. The agent could also open `keystile.db` directly.

So run agents as a different OS user from the server, or in another
container. The [systemd unit](/keystile/deploy/systemd/) and the
[container image](/keystile/deploy/containers/) run keystile as a user of
its own.

`keystile run` starts the agent as the user who runs it. If you started the
server by hand as that same user, the agent is not kept apart. Do that only
with agents that you would trust with the credentials anyway.

## When agents run on the server's machine

An agent's user on the server's machine can reach more than an agent
elsewhere:

- Browsers send the Web UI's cookie to every port of the host, not only to
  keystile's. A page that an agent serves on another port can receive it.
- Any user can listen on ports 1024 and above. While keystile is stopped,
  an agent can listen on `14321` or `14322`, and receive what is sent there.

So on that machine:

1. Serve the Web UI over HTTPS at a host name, with `--secure-cookies` and
   a reverse proxy on the Unix socket, as in
   [Put keystile on the network](/keystile/deploy/network/). Open the Web
   UI only at that name, not at `http://127.0.0.1:14321`.
2. Point the commands at that name, as yourself and as the agent's user.
   They check its certificate, so no other listener can answer for it.

   ```sh
   export KEYSTILE_ENDPOINT=https://keystile.example.com
   ```

3. On Linux, move the listeners below 1024, where only root and services
   with `CAP_NET_BIND_SERVICE` can listen. In the
   [systemd unit](/keystile/deploy/systemd/), add the two flags to
   `ExecStart` and the capability to `[Service]`:

   ```ini
   ExecStart=/usr/local/bin/keystile server --secure-cookies \
     --listen 127.0.0.1:432 --proxy-listen 127.0.0.1:433 \
     ...
   AmbientCapabilities=CAP_NET_BIND_SERVICE
   ```

   Check that `sysctl net.ipv4.ip_unprivileged_port_start` prints `1024`.
   macOS lets any user listen on low ports of all addresses (`0.0.0.0`),
   so this step does not help there.

## Before you begin

- An agent with access to a vault, such as `bot` on `main`. See
  [Getting started](/keystile/start/getting-started/).
- Your API token, with the `member` role or higher on the vault.
- An OS user for the agent, other than the server's user and your own.

## Give the agent a run token

A run token (`ks_run_...`) can only create and revoke sessions of one agent
on one vault. `keystile run` refuses API tokens, because the agent can read
whatever token `keystile run` was given. See
[Run tokens](/keystile/how-it-works/authentication/#run-tokens).

1. As yourself, read your API token into `KEYSTILE_TOKEN`. Paste the
   `ks_api_...` token and press Enter. Nothing is shown.

   ```sh
   read -rs KEYSTILE_TOKEN
   ```

   Then export it:

   ```sh
   export KEYSTILE_TOKEN
   ```

2. Create a run token for the agent and the vault. If the server is not on
   `http://127.0.0.1:14321`, set `KEYSTILE_ENDPOINT` to its Web API first.

   ```sh
   keystile run-token create --name laptop --agent bot --vault main
   ```

   It prints the run token, `ks_run_...`, once. You can also create one on
   the agent's page of the Web UI, under **Run tokens**.

3. Give the run token to the agent's user, and to no one else.
4. As the agent's user, read the run token into `KEYSTILE_TOKEN`. Paste the
   `ks_run_...` token and press Enter. Nothing is shown.

   ```sh
   read -rs KEYSTILE_TOKEN
   ```

   Then export it, and run the agent with `keystile run`:

   ```sh
   export KEYSTILE_TOKEN
   keystile run -- <command>
   ```

   Set `KEYSTILE_ENDPOINT` here too if the server is not on
   `http://127.0.0.1:14321`. `keystile run` removes `KEYSTILE_TOKEN` from
   the command's environment.

Your API token, the master password and the server's files stay out of the
agent user's reach.

## Give a tool the proxy environment

Some tools start the agent themselves. For such a tool, print the proxy
environment with the run token, and give the tool the output instead of the
run token. Put the CA certificate in a file `<file>` that the agent's user
can read:

```sh
keystile run --print-env --ca-file <file>
chmod 644 <file>
```

It prints the variables to set:

```
export HTTPS_PROXY=http://ks_sess_...:main@127.0.0.1:14322
...
export SSL_CERT_FILE=<file>
...
export KEYSTILE_ENDPOINT=http://127.0.0.1:14321
```

keystile writes the certificate readable only by you, so `chmod 644` it. The
certificate is not secret. Without `--ca-file`, the variables point to a
temporary file of yours, and every TLS connection of the agent fails.

The session of `--print-env` lasts until it expires or you revoke it.

## Revoke a run token

A run token in the wrong hands can create sessions of its agent on its vault
until you revoke it. Revoking a session does not stop it, because it can
create another. Revoke the run token instead. That also revokes the active
sessions it created.

1. Find the run token's ID:

   ```sh
   keystile run-token list
   ```

   ```
   560c1295-c72c-4826-9e79-599ca7c0e5c2	laptop	bot	main	-
   ```

2. Revoke it:

   ```sh
   keystile run-token revoke 560c1295-c72c-4826-9e79-599ca7c0e5c2
   ```

You can also revoke it on the agent's page of the Web UI.
