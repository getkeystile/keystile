# Deploying keystile

keystile is one process, `keystile server`, with two listeners:

- the Web UI and the Web API, on `127.0.0.1:14321` by default (`--listen`);
- the proxy that agents use, on `127.0.0.1:14322` by default
  (`--proxy-listen`, or `--no-proxy` to turn it off).

Proxy URLs that keystile hands out (`proxy_url`, `keystile run`) name the
address the proxy listens on, with loopback for `0.0.0.0` and `::`. Where
agents reach it by another name, give that with `--proxy-public-address`
(`KEYSTILE_PROXY_PUBLIC_ADDRESS`), such as `keystile:14322` or
`[fd00::1]:14322`.

If either cannot listen, or stops, the server exits with a non-zero status,
so that systemd's `Restart=` or the container runtime notices. `SIGTERM` or
`SIGINT` stops it with status 0, also as PID 1 in a container.

Everything is in one SQLite database, `keystile.db`, in the data directory
(`--data-dir` or `KEYSTILE_DATA_DIR`), or in a PostgreSQL database
([PostgreSQL](#postgresql)). Credentials in it are encrypted with a
data key, which is wrapped with the master password. The master password is
not stored anywhere: the server needs it each time it starts.

## Keep agents apart from the server

keystile keeps credentials away from agents only if agents cannot read what
the server can. Run agents as a different OS user from the server, or in
another container. An agent running as the server's user could read the
master password from the server's environment (`/proc/<pid>/environ`), from
the password file, or from memory, and could open `keystile.db` directly.
The systemd unit and the container image below run keystile as a user of its
own. `keystile run` starts the agent as the user who runs it, so if you
started the server by hand as that same user, the agent is not kept apart.
Do that only with agents that you would trust with the credentials anyway.

`keystile run` takes only a run token (`ks_run_...`), which can create, and
revoke, the sessions of one agent on one vault, and refuses API tokens,
since the agent can read whatever token `keystile run` was given
(see [architecture.md](architecture.md#run-tokens)). For an agent under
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

## Getting keystile

- With the install script:

  ```sh
  curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sh
  ```

  It downloads the binary for this machine, checks it against the release's
  `checksums.txt`, and, if `gh` is installed and logged in, with
  `gh attestation verify`. It puts `keystile` in `KEYSTILE_INSTALL_DIR`, or
  in `/usr/local/bin` if it can write there, otherwise in `~/.local/bin`, and
  never runs `sudo`. `KEYSTILE_VERSION` chooses a version (by default, the
  latest).
- With Homebrew, on macOS (Apple silicon) or Linux:
  `brew install getkeystile/tap/keystile`. The formula installs the same
  binaries.
- With mise: `mise use github:getkeystile/keystile`, which takes the same
  archive for this machine from the GitHub releases.
- As a single binary: download
  `keystile_<version>_<os>_<arch>.tar.gz` for `darwin_arm64` (macOS 14 or
  later on Apple silicon), `linux_amd64` or `linux_arm64` from the
  [GitHub releases](https://github.com/getkeystile/keystile/releases), check
  it against `checksums.txt` and with
  `gh attestation verify <file> --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml`,
  and put
  `keystile` on the `PATH`. It needs nothing else: the libraries are linked
  in (on Linux, statically with musl). Each archive also holds `LICENSE`,
  `THIRD_PARTY_LICENSES` (the licenses of those libraries) and `README.md`.
- With Nix, built from source:
  `nix run github:getkeystile/keystile/v<version> -- --help`, or
  `nix profile install github:getkeystile/keystile/v<version>` (without
  `/v<version>`, it builds main).
- As a container image: `ghcr.io/getkeystile/keystile:<version>`, or the
  same image on Docker Hub as `getkeystile/keystile:<version>`, for
  amd64 and arm64. The image holds only the Linux binary above, the CA
  certificates, and `LICENSE`,
  `THIRD_PARTY_LICENSES` and `CA_CERTIFICATES` (their license) in
  `/usr/share/doc/keystile`: no shell. It runs as
  user 65532, keeps its data in the `/data` volume and starts
  `keystile server` on `0.0.0.0:14321` and `0.0.0.0:14322`. Its provenance can be checked with
  `gh attestation verify oci://ghcr.io/getkeystile/keystile:<version> --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml`
  (or `oci://docker.io/getkeystile/keystile:<version>`).

## First start

```sh
keystile init --email you@example.com --data-dir /var/lib/keystile
```

`init` asks for the master password and the first owner's password (at least
12 characters each), or reads them from `--master-password-file` and
`--owner-password-file`, or from `KEYSTILE_MASTER_PASSWORD` and
`KEYSTILE_OWNER_PASSWORD`. Keep the master password somewhere safe and apart
from the backups: without it, the credentials cannot be decrypted.

`keystile doctor` checks the setup before the server starts, with the same
options as `keystile server`: the data directory and its mode, the database,
the CA, the addresses and the OpenID Connect provider, and the master
password when it is given. It changes nothing; see [cli.md](cli.md#doctor).

## Giving the server the master password

In order of preference:

1. A file readable only by keystile, with `--master-password-file`. With
   systemd, use a credential (below), so that the file lives in memory.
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

## Network

**The Web UI and the API** serve plain HTTP. To reach them from other machines,
put a reverse proxy in front, such as Caddy, nginx, Traefik or Envoy, that:

1. Terminates TLS. Start keystile with `--secure-cookies` so that the UI's
   cookie is marked `Secure`.
2. Reads a request body before it passes the request on, so that a client
   sending a body slowly cannot hold one of keystile's 32 Web connections
   (`--web-max-connections`). Caddy: `request_buffers`; nginx does it by
   default (`proxy_request_buffering`); Traefik: the Buffering middleware;
   Envoy: the buffer filter.
3. Adds the address it was reached from to `X-Forwarded-For`, rather than
   passing on what the client sent. keystile reads the header only from a
   proxy named with `--trusted-proxy`
   ([architecture](architecture.md#ways-to-authenticate)); without it, every
   client has the proxy's address and shares one limit on failed logins.
   Anyone who can connect to the Web listener directly from a trusted range can
   claim any address, agents on the same machine included; for them only the
   limit per email is left.
   Caddy and Traefik do this by default. nginx needs
   `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;`, and Envoy
   `use_remote_address: true`; otherwise they pass on the client's header, and
   over the socket below a client could claim any address.
4. On the same machine, connects over the Unix socket of `--listen-socket`.
   Only the socket's owner and group can connect, so its `X-Forwarded-For` is
   read without `--trusted-proxy`, and agents on the machine cannot claim
   another address. `--listen-socket-group` gives the socket the proxy's group.
   Put the socket in a directory that only keystile (and root) can write to,
   such as the `RuntimeDirectory` below; keystile refuses any other.

For example, Caddy on the same machine, with the [systemd unit](#systemd)
below:

```
keystile.example.com {
    reverse_proxy unix//run/keystile/web.sock {
        request_buffers 1MB
    }
}
```

Caddy ignores the `X-Forwarded-For` that its own clients send. The command
line and agents keep using `--listen`.

**The proxy** is a forward proxy (`HTTPS_PROXY`), not something a reverse
proxy can sit in front of. Agents send their session tokens to it over plain
HTTP, so keep it on loopback (agents on the same machine) or on a network that
you trust, such as a VPN. Do not expose it to the internet. By default it
refuses to connect to loopback, private and link-local addresses. For
services on your own network, allow their addresses with
`--allow-private-upstream`, a CIDR block or one address, repeated or separated
by commas:

```sh
keystile server --allow-private-upstream 10.1.0.0/16,192.168.1.5
```

Allow as little as you can: an agent can reach every service at these
addresses, through any host name that resolves to them.
`--allow-private-upstream 0.0.0.0/0,::/0` allows all of them. Each family
needs its own blocks: `::/0` is IPv6 only, and IPv4 addresses mapped into
IPv6 are written as IPv4.

Both listeners limit the connections that they hold, and keystile limits the
sessions of each agent. The flags, with their defaults:

| Flag | Default | What |
|---|---|---|
| `--proxy-max-connections` | 100 | Proxy connections at once; more wait. |
| `--proxy-max-connections-per-agent` | 64 | Proxy connections of one agent at once, across its sessions; one more gets 429. |
| `--proxy-auth-timeout` | 10 s | Wait for the first request's headers on a new proxy connection. |
| `--proxy-header-timeout` | 60 s | Wait for the next request's headers, and for the TLS handshake after CONNECT. |
| `--proxy-response-timeout` | 600 s | Wait for an upstream's response headers; then 504. |
| `--web-max-connections` | 32 | Web API and UI connections at once; more wait. |
| `--web-request-timeout` | 30 s | Time for each Web request to arrive and be answered. |
| `--listen-socket` | none | A Unix socket for the Web API and UI too, with its own connection limit; its `X-Forwarded-For` is read. |
| `--listen-socket-group` | keystile's | The socket's group; keystile must be a member. |
| `--proxy-public-address` | `--proxy-listen` | Where agents reach the proxy, as proxy URLs name it; loopback for `0.0.0.0` and `::` without it. |
| `--trusted-proxy` | none | A reverse proxy's address or range, whose `X-Forwarded-For` gives the Web client's address; repeat for more. |
| `--max-sessions-per-agent` | 10 | Active sessions of one agent, across its vaults; one more gets 409. |

A proxy connection uses two file descriptors and a Web connection one, so with
the defaults keystile needs about 240 for connections. Keep the total under the
limit on open files (`ulimit -n`, 256 by default on macOS; raise it, for
example with `LimitNOFILE=` under systemd, before raising the maximums).

Agents must trust keystile's CA, whose certificate is at `/api/v1/ca.pem`.
`keystile run` sets that up for the command it runs; other agents need
`SSL_CERT_FILE` (and the like for Node.js, Python and others) pointed at it.

## Log in with an OpenID Connect provider

Users can log in to the Web UI with a provider such as Google, Authentik,
Keycloak or Pocket ID, as well as with passwords. How it works is in
[architecture.md](architecture.md#openid-connect).

1. At the provider, create a client (an application) with the redirect URI
   `<public-url>/oidc/callback`, such as
   `https://keystile.example.com/oidc/callback`, and the scopes `openid` and
   `email`.
2. Start the server with the provider's issuer, exactly as its
   `/.well-known/openid-configuration` gives it (a trailing slash matters):

   - Authentik: `https://<host>/application/o/<slug>/`, with the slash.
   - Pocket ID: its `APP_URL`, such as `https://id.example.com`.
   - Keycloak: copy `issuer` from
     `https://<host>/realms/<realm>/.well-known/openid-configuration`.

   ```sh
   keystile server --secure-cookies \
     --public-url https://keystile.example.com \
     --oidc-issuer https://accounts.google.com \
     --oidc-client-id <client ID> \
     --oidc-client-secret-file ${CREDENTIALS_DIRECTORY}/oidc-client-secret \
     --oidc-name Google
   ```

   Keep the secret file like the master password's: with the
   [systemd unit](#systemd), add
   `LoadCredential=oidc-client-secret:/etc/keystile/oidc-client-secret`. Or
   use `KEYSTILE_OIDC_CLIENT_SECRET`. A public client
   needs no secret. `--oidc-ca-file` trusts a private CA for the provider.
3. Link each user: they log in with their password and press "Link a ...
   account" on the account page, or an owner creates a link URL for them
   on the Users page (it works once, for 24 hours). Identities that are not
   linked cannot log in; keystile never creates users.

`--no-password-login` then turns passwords off for every user, owners too,
in the login form and for HTTP Basic on `POST /api/v1/tokens`, so link
every user first. If the provider fails, restart the server without
`--no-password-login` (or `KEYSTILE_NO_PASSWORD_LOGIN`) and log in with a
password.

## Connect OAuth credentials

Start the server with `--public-url` (or `KEYSTILE_PUBLIC_URL`) to connect
OAuth credentials from the Credentials tab, besides pasting a refresh token.
At the provider, create a client with the redirect URL
`<public-url>/oauth/callback`. In the form, give the provider's authorization
URL and token URL, from its documentation; add the parameters it needs to give
a refresh token to the authorization URL, such as Google's
`access_type=offline&prompt=consent`. How it works is in
[architecture.md](architecture.md#oauth-credentials).

## systemd

The unit below runs `/usr/local/bin/keystile`. With Nix, put keystile there
with an out link, which also keeps the build from being garbage-collected:

```sh
sudo nix build github:getkeystile/keystile --out-link /opt/keystile
sudo ln -s /opt/keystile/bin/keystile /usr/local/bin/keystile
```

To upgrade, run the `nix build` again and restart the service.

```ini
# /etc/systemd/system/keystile.service
[Unit]
Description=keystile
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/keystile server --secure-cookies \
  --listen-socket /run/keystile/web.sock --listen-socket-group caddy \
  --master-password-file ${CREDENTIALS_DIRECTORY}/master-password
Environment=KEYSTILE_DATA_DIR=/var/lib/keystile
LoadCredential=master-password:/etc/keystile/master-password
DynamicUser=yes
StateDirectory=keystile
StateDirectoryMode=0700
RuntimeDirectory=keystile
SupplementaryGroups=caddy
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

`/etc/keystile/master-password` is readable by root only; systemd hands a
copy to the service. `RuntimeDirectory` makes `/run/keystile` for the socket,
which only the service and the group `caddy` can connect to; without Caddy on
the machine, leave out `--listen-socket`, `--listen-socket-group` and
`SupplementaryGroups`. With `DynamicUser`, run `keystile init` once as a
transient unit so that the data directory belongs to the service:

```sh
systemd-run --pty -p DynamicUser=yes -p StateDirectory=keystile \
  -E KEYSTILE_DATA_DIR=/var/lib/keystile \
  /usr/local/bin/keystile init --email you@example.com
```

## Containers

The image runs as user 65532, and a bind mount keeps the file's owner and
mode from the host, so the container cannot read a password file that only
root can. Give it a copy that user 65532 owns:

```sh
sudo install -o 65532 -g 65532 -m 0400 /etc/keystile/master-password \
  /etc/keystile/master-password.container
docker volume create keystile-data
docker network create keystile
docker run --rm -it -v keystile-data:/data \
  ghcr.io/getkeystile/keystile:<version> init --email you@example.com
docker run -d --name keystile --restart unless-stopped \
  --network keystile \
  -v keystile-data:/data \
  -v /etc/keystile/master-password.container:/run/secrets/master-password:ro \
  -p 127.0.0.1:14321:14321 \
  ghcr.io/getkeystile/keystile:<version> \
  server --listen 0.0.0.0:14321 --proxy-listen 0.0.0.0:14322 \
  --proxy-public-address keystile:14322 \
  --master-password-file /run/secrets/master-password
```

Agent containers started with `--network keystile` reach the proxy at
`keystile:14322`, the address that `--proxy-public-address` puts in proxy
URLs, and the Web API at `http://keystile:14321`, directly: `keystile run
--endpoint http://keystile:14321` puts `keystile` in `NO_PROXY`. Every proxy URL then names
`keystile:14322`, so agents on the host cannot use them. If agents run only on
the host, leave out `--network` and `--proxy-public-address`, and add
`-p 127.0.0.1:14322:14322`.

The `proposals_url` that a refused agent gets comes from `--public-url`, else
from the address the Web API listens on, with `0.0.0.0` turned into
`127.0.0.1` ([Proposals](architecture.md#proposals)). With the example above,
it is `http://127.0.0.1:14321`, which an agent container cannot reach. The
`keystile-agent` skill and `keystile doctor` propose at
`$KEYSTILE_ENDPOINT/api/v1/session/proposals` and read `proposals_url` only
as a sign that the vault takes proposals, so `--public-url` only has to be an
address that browsers reach. Do not set `--public-url` to
`http://keystile:14321`: OpenID Connect and connecting OAuth credentials send
browsers back to it, and the browser on the host cannot reach that name.

With Podman, a secret does the same without the copy:
`podman secret create keystile-master-password /etc/keystile/master-password`,
then `--secret keystile-master-password,target=master-password,uid=65532,mode=0400`
in place of the second `-v`.

The Web API is published on loopback only, and the proxy not at all; see
[Network](#network) before publishing them elsewhere.

## PostgreSQL

keystile can keep its data in PostgreSQL 13 or later instead of the data
directory. Give the database's URL in a file readable only by keystile, with
`--database-url-file`, or in `KEYSTILE_DATABASE_URL`, which keystile empties
after reading it. The commands that open the database (`init`, `server`,
`ca`, `doctor`) take both; there is no flag for the URL itself, which the
process list would show.

```sh
printf 'postgresql://keystile:<password>@db.example.com/keystile?sslmode=verify-full&sslrootcert=/etc/keystile/db-ca.pem\n' \
  > /etc/keystile/database-url
chmod 600 /etc/keystile/database-url
keystile init --email you@example.com --database-url-file /etc/keystile/database-url
```

- The role needs to create tables in the database the first time, and when a
  new version migrates it.
- The password can stay out of the URL: libpq reads `~/.pgpass`, or the file
  in `PGPASSFILE`.
- Use `sslmode=verify-full` for a server on another machine, with
  `sslrootcert` naming the CA that signed the server's certificate;
  `keystile doctor` warns otherwise. For a public CA,
  `sslrootcert=system` with `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`
  works too: the release binaries do not know the system's default place.
  They cannot log in with Kerberos (GSSAPI).
- keystile shows and logs the URL with `***` for its password, and
  `keystile run` does not pass `KEYSTILE_DATABASE_URL` on to its command.
- Several servers can share the database: see
  [Several servers](#several-servers).

To move from the data directory to PostgreSQL, stop the server, and copy the
database with `keystile migrate-db`. It takes the data directory as the other
commands do, and the URL as above:

```sh
keystile migrate-db --data-dir /var/lib/keystile \
  --database-url-file /etc/keystile/database-url --dry-run
keystile migrate-db --data-dir /var/lib/keystile \
  --database-url-file /etc/keystile/database-url
```

`--dry-run` counts the rows of each table and copies nothing. The PostgreSQL
database must be empty: one with tables of something else, or a keystile
database of another version, is refused and left as it is. The copy is one
transaction, so a failure leaves the database empty. The master password
stays the same. The data directory is not changed: it stays as a copy of the
moment it was moved, and starting the server without the URL goes back to
it, without what was written to PostgreSQL since. In that copy, the tokens
and sessions revoked after the move still work: once the server runs on
PostgreSQL, move the data directory where no server can open it. Rows that
a running server writes during the copy are lost, so stop it first.

With systemd, pass the file as a credential, like the master password:
`LoadCredential=database-url:/etc/keystile/database-url` and
`--database-url-file ${CREDENTIALS_DIRECTORY}/database-url`, without
`KEYSTILE_DATA_DIR` and `StateDirectory`.

Back up with `pg_dump -Fc`, and restore into an empty database with
`pg_restore`. As with SQLite, the backup holds the credentials encrypted, and
restoring it needs the master password that was in use when it was taken;
read the end of [Backups](#backups) on what a restore brings back.

## Several servers

Servers on one PostgreSQL database share everything that matters: users,
vaults, sessions, the CA, OpenID Connect logins and OAuth connections that
wait for the provider, and the request log. A browser or an agent can reach any of them, so no
sticky sessions are needed, and revoking a session or an access takes effect
on all of them at once.

- Run `keystile init` once. Start every server with the same master
  password; each one opens the data key with it.
- Servers may start together: one applies the migrations, the others wait
  for it. To upgrade, stop them all, then start the new version: an older
  server does not open a database that a newer one migrated.
- The Web API and UI: put an HTTP (L7) load balancer in front, which
  terminates TLS and adds `X-Forwarded-For`, as in [Network](#network). Name
  it with `--trusted-proxy` on every server, and use `--secure-cookies`. A
  TCP (L4) balancer works too, but then every client has the balancer's
  address for the limits on failed logins. Name only the balancer in
  `--trusted-proxy`, and let a firewall open `--listen` to the balancer
  alone: otherwise an agent that reaches a server directly can claim any
  address in `X-Forwarded-For`.
- The proxy: agents connect with CONNECT and keep the connection, so only a
  TCP (L4) balancer fits. Give every server the balancer's address with
  `--proxy-public-address`, so that `keystile run` and the proxy URLs point
  agents there.
- Give every server the same flags, `--max-sessions-per-agent` above all:
  the sessions are counted in the database, against the limit of the server
  that creates one.

The limits on login attempts and on connections are per server: each
server keeps them in its memory, so they grow with the number of servers.

- Failed logins, by client address and by email: with three servers, an
  attacker gets three times the attempts.
- `--proxy-max-connections`, `--proxy-max-connections-per-agent` and
  `--web-max-connections`: they protect each process, so per server is what
  they mean.

OAuth credentials are refreshed by one server at a time: the server that
takes the lease in the database asks the token endpoint, and the others use
the access token while it lasts or wait for the new one. A failure's pause
is in the database too, so no server asks again before it ends. Each
outcome raises the credential's generation, so that a server that was slow
cannot write over a newer token.

Each server also issues and caches its own leaf certificates for the
upstream hosts, all from the same CA, and fetches the provider's discovery
document and keys itself. Every server trims the request log every 15
minutes; the same delete run twice leaves the same rows.

## Backups

The steps below are for SQLite; for PostgreSQL, see
[PostgreSQL](#postgresql).

Back up the data directory. While the server runs, copy the database with
SQLite's online backup rather than copying the file:

```sh
sqlite3 /var/lib/keystile/keystile.db ".backup /backup/keystile.db"
```

With the container image, the database is in a volume that the host may not
reach (with Docker Desktop, volumes are inside a virtual machine), and the
image has no `sqlite3`. Take the backup from a throwaway container that has it, with the
volume attached; this one writes `keystile.db` to the current directory:

```sh
docker run --rm -v keystile-data:/data -v "$PWD":/backup alpine:3.23 \
  sh -c 'umask 077 && apk add --no-cache sqlite >/dev/null &&
         sqlite3 /data/keystile.db ".backup /backup/keystile.db"'
```

The backup holds the credentials encrypted, the hashes of passwords and
tokens, and the request log. Restoring it needs the master password that was
in use when it was taken.

To restore:

1. Stop the server.
2. Move `keystile.db-wal` and `keystile.db-shm` out of the data directory, if
   they are there. They are left behind when the server did not stop
   cleanly (a crash, `kill -9`), and SQLite would apply the old database's
   later writes from them to the restored one.
3. Replace `keystile.db` with the backup, owned by the server's user and
   readable only by it.
4. Start the server, with the master password that was in use when the
   backup was taken.

With the container image, do steps 2 and 3 in a throwaway container:

```sh
docker stop keystile
docker run --rm -v keystile-data:/data -v "$PWD":/backup:ro alpine:3.23 \
  sh -c 'mkdir /data/before-restore && mv /data/keystile.db* /data/before-restore/ &&
         install -o 65532 -g 65532 -m 600 /backup/keystile.db /data/keystile.db'
docker start keystile
```

The old files stay in `before-restore` in the volume until you remove them.

A restore also brings back what was changed after the backup: tokens revoked
since then work again, access that was removed is back, and changed passwords
are the old ones again. After a restore, look over the API tokens and the run
tokens, and revoke those that are not needed.

## Upgrades

Back up first. A new version migrates the database when it starts; an older
version does not open a database that a newer one migrated. The new
version's `keystile doctor` says whether it will migrate, without migrating.

## When an agent is refused

A refused request often looks like a network failure to the agent (see
[agents.md](agents.md#when-keystile-refuses-a-request) for what each client
shows). Look in the vault's Log tab in the UI (or
`GET /api/v1/vaults/{vault}/logs`): the refusal is there, with the host and
the reason. Then add a service for the host, or set the policy to
`passthrough` to let requests to other hosts through unchanged.

When nothing gets through, run `keystile doctor` in the agent's place (under
`keystile run`): it checks the proxy variables, the proxy, the session and
the CA.

## Request log

The server keeps 7 days of request log and at most 10,000 rows per vault by
default; change both under Settings in the UI or with `PATCH /api/v1/settings`.
