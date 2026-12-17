---
title: Put keystile on the network
---

By default, keystile listens on loopback only. This page shows how to let
people on other machines reach the Web UI, where to keep the proxy, and how
to let the proxy reach services on your own network.

## Before you begin

- keystile runs as a service, as in [systemd](/keystile/deploy/systemd/) or
  [Containers](/keystile/deploy/containers/).
- A reverse proxy that terminates TLS, such as Caddy, nginx, Traefik or
  Envoy.

## Put the Web UI behind a reverse proxy

The Web UI and the Web API serve plain HTTP, so other machines reach them
through a reverse proxy. Do this also when agents run on keystile's
machine: see
[Keep agents apart](/keystile/deploy/keep-agents-apart/#when-agents-run-on-the-servers-machine).

1. Start keystile with `--secure-cookies`, so that browsers send the Web
   UI's cookie over HTTPS only.
2. Set up the reverse proxy to read each request body before it passes the
   request on, and to set `X-Forwarded-For` itself. The table below shows
   how.
3. Tell keystile where the reverse proxy is:
   - On the same machine, connect it over a Unix socket with
     `--listen-socket`, as in the example below.
   - On another machine, pass its address or range with `--trusted-proxy`,
     and firewall the `--listen` port so that only the reverse proxy
     reaches it.

| Reverse proxy | Read the body first | Set `X-Forwarded-For` |
|---|---|---|
| Caddy | `request_buffers` | by default |
| nginx | by default | `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;` |
| Traefik | the Buffering middleware | by default |
| Envoy | the buffer filter | `use_remote_address: true` |

keystile counts failed logins by the client's address, which it reads from
`X-Forwarded-For` only on the socket or from a trusted proxy. For why, see
[Authentication](/keystile/how-it-works/authentication/#ways-to-authenticate).

### Example: Caddy on the same machine

With the [systemd unit](/keystile/deploy/systemd/), keystile listens on
`/run/keystile/web.sock`, and `--listen-socket-group caddy` lets Caddy
connect to it:

```
keystile.example.com {
    reverse_proxy unix//run/keystile/web.sock {
        request_buffers 1MB
    }
}
```

The socket's directory must be writable by keystile and root only. Otherwise
keystile does not start, and says
`its group or others can write to it`.

`keystile run` and the other commands do not connect to the socket. They
reach the Web API on `--listen`, or through the reverse proxy with
`--endpoint https://keystile.example.com`.

## Keep the proxy on a trusted network

:::caution
Agents send their session tokens to the proxy in plain HTTP. Keep
`--proxy-listen` on loopback, or on a network that you trust, such as a VPN.
Do not expose it to the internet.
:::

The proxy is a forward proxy that agents name in `HTTPS_PROXY`. A reverse
proxy cannot sit in front of it.

## Let the proxy reach your own network

The proxy refuses to connect to loopback, private and link-local addresses.
To let agents reach services on your own network, allow their addresses with
`--allow-private-upstream`. Give a CIDR block or one address, and repeat the
flag or separate them with commas:

```sh
keystile server --allow-private-upstream 10.1.0.0/16,192.168.1.5
```

Allow as little as you can. An agent can reach every service at these
addresses, through any host name that resolves to them.

IPv4 and IPv6 need their own blocks: `0.0.0.0/0,::/0` allows everything.
Write IPv4 addresses mapped into IPv6 as IPv4.

An HTTPS server with an RSA key under 2048 bits in its certificate or its CA,
or that takes only DHE over TLS 1.2, is refused. Give it a new certificate
first. See [The upstream](/keystile/how-it-works/proxy-flow/#the-upstream).

## Make agents trust keystile's CA

`keystile run` does this for the command it runs. For an agent that you
start another way, point `SSL_CERT_FILE`, and the variables of Node.js,
Python and others, at the certificate from `/api/v1/ca.pem`. See
[Setting up agents](/keystile/agents/).

## Raise the limit on open files

With the default connection limits, keystile needs about 240 file
descriptors. macOS allows 256 by default (`ulimit -n`). Raise that limit
before you raise keystile's, for example with `LimitNOFILE=` under systemd.
The flags and their defaults are in
[Limits on connections](/keystile/how-it-works/limits/).
