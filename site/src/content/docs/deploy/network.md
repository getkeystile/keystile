---
title: Network
---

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
   ([Authentication and permissions](/keystile/how-it-works/authentication/#ways-to-authenticate)); without it, every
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
   such as the `RuntimeDirectory` of the [systemd unit](/keystile/deploy/systemd/); keystile refuses any other.

For example, Caddy on the same machine, with the [systemd unit](/keystile/deploy/systemd/):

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
