---
title: Proxy flow
---

The agent's environment, as `keystile run` sets it:

```
HTTPS_PROXY=http://<session token>:<vault>@127.0.0.1:14322
HTTP_PROXY=<same>
https_proxy, http_proxy=<same>
NO_PROXY, no_proxy=localhost,127.0.0.1,::1,<the Web API's host>
SSL_CERT_FILE, NIX_SSL_CERT_FILE, NODE_EXTRA_CA_CERTS, REQUESTS_CA_BUNDLE,
CURL_CA_BUNDLE, GIT_SSL_CAINFO, DENO_CERT=<path to the keystile CA certificate>
NODE_USE_ENV_PROXY=1
```

`NIX_SSL_CERT_FILE` is there because nixpkgs' OpenSSL reads it before
`SSL_CERT_FILE`.
The Web API's host, from `--endpoint`, skips the proxy because the agent
calls the Web API itself (`GET /api/v1/session`, proposals), and the proxy
would refuse it as a host that no service names; a service whose upstream is
that host, or for most clients one of its subdomains, on any port, gets its
requests directly, without credentials.
`keystile run` also passes `KEYSTILE_ENDPOINT`, and for an HTTPS Web API
`KEYSTILE_ENDPOINT_CA_FILE`: the trust it started with, which `keystile
doctor` uses only to call the Web API
([ADR 018](https://github.com/getkeystile/keystile/blob/main/docs/adr/018-pass-the-original-trust-to-doctor.md)).
The command line checks an HTTPS Web API's certificate with ocaml-tls
against the trust in [Command line](/keystile/reference/cli/#an-https-web-api)
([ADR 019](https://github.com/getkeystile/keystile/blob/main/docs/adr/019-the-cli-calls-the-web-api-with-ocaml-tls.md)), and
against the host name, or the IP address when the endpoint gives one. Like the proxy
upstream, a host that is neither (a last label of digits only) is refused
with `unreachable` without connecting.

Clients send the user and password of the proxy URL as
`Proxy-Authorization: Basic base64(token:vault)`. keystile also accepts
`Proxy-Authorization: Bearer <token>`. The vault part is optional, since a
session belongs to one vault; when it is present, it must name that vault.

For HTTPS:

1. The client sends `CONNECT api.example.com:443`.
2. keystile reads the token from `Proxy-Authorization`, hashes it, and looks
   up a session that is not expired or revoked, whose agent still has access
   to the vault. Otherwise it answers `407`.
3. If no enabled service of the vault matches the host and port (whatever the
   path) and the vault's policy is `deny`, keystile answers `403` with a body
   that names the host and the vault, and logs the denial. No TLS
   interception happens.
4. keystile answers `200 Connection established`, and performs a TLS server
   handshake with a certificate for `api.example.com` that its CA signs. The
   certificate is issued on first use and cached in memory (ECDSA P-256 key,
   valid for 7 days, `subjectAltName` = the host). ALPN offers `http/1.1`
   only.
5. keystile reads HTTP/1.1 requests on the decrypted connection, one after
   another (keep-alive). A request has a body only when it has
   `Transfer-Encoding: chunked` or a `Content-Length` above 0, whatever its
   method; any other `Transfer-Encoding` or a `Content-Length` that is not
   a plain number answers 400. The `Host` header is set to the host and
   port of `CONNECT`. For each request:
   1. It matches the services of the vault against host, port and path. With
      no match, the policy decides: `deny` answers 403, `passthrough`
      forwards the request without credentials. A disabled service answers
      403.
   2. It decrypts the referenced credentials (with the DEK in memory), sets
      the header of the auth type, applies substitutions, and removes
      hop-by-hop headers and `Proxy-Authorization`. An OAuth credential's
      access token is refreshed first when it is about to expire
      ([OAuth credentials](/keystile/how-it-works/oauth-credentials/)).
   3. It resolves the upstream host, refuses addresses in private, loopback,
      link-local and metadata ranges unless `--allow-private-upstream` lists
      them, and connects with TLS to an address that it allowed. It checks
      the resolved addresses, not the name, so a name that resolves to a
      refused address (DNS rebinding) is refused too. The upstream certificate is verified against the
      system trust store and the host name. A host that TLS cannot check
      as a name or an IP address (a last label of digits only) gets 502
      without connecting.
   4. It forwards the request and streams the response back. If the
      response is a WebSocket upgrade (`101`), it relays bytes in both
      directions from then on. keystile answers `Expect: 100-continue`
      itself and does not send `Expect` upstream; other informational
      responses from upstream (`100`, `103`) are dropped. The status lines
      and headers before the body, informational responses included, may
      take about 64 KiB (counted with what is read ahead); a longer head
      gets 502. In a body, a chunk's size line or the trailer, in either
      direction, must end within 128 KiB: else the agent's request gets
      400, and the upstream's response is cut off.
   5. It writes a row in the request log.
6. The session is checked again for each request, so a revoked or expired
   session stops working on open connections too. A WebSocket connection is
   the exception: once it is upgraded, keystile relays bytes without looking
   at them, so the connection stays open until either side closes it. New
   requests and connections on the session are refused.

For plain HTTP, the client sends an absolute-form request
(`GET http://api.example.com/x`) to the proxy, with `Proxy-Authorization` on
each request. keystile applies step 5 without TLS, with the `Host` header
set from the request target. Only services with a port match plain HTTP.
The hop from the agent to the proxy is plain HTTP in both cases, so the
proxy should listen on loopback or on a trusted network.
