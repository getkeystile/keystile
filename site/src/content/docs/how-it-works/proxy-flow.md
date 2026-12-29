---
title: Proxy flow
---

This page follows one HTTPS request through keystile, then a plain HTTP one.
The credential is added only on the way from keystile to the upstream.

<figure style="overflow-x: auto">
  <a class="dark:sl-hidden" href="/keystile/images/request-flow-light.svg"><img style="min-width: 520px" src="/keystile/images/request-flow-light.svg" width="740" height="744" alt="One HTTPS request through keystile. The agent sends CONNECT api.github.com:443 with its session token; keystile checks the session (else 407), and in a deny vault with no enabled service for the host and port answers 403 and logs it. keystile answers 200 Connection established and does TLS with a certificate from its own CA. The agent sends GET /user without a credential. keystile matches a service by host, port and path and adds its credential, connects to the upstream with TLS checked against the system trust store and the host name, and sends the request. The response is streamed back, and keystile writes a row in the request log."></a>
  <a class="light:sl-hidden" href="/keystile/images/request-flow-dark.svg"><img style="min-width: 520px" src="/keystile/images/request-flow-dark.svg" width="740" height="744" alt="One HTTPS request through keystile. The agent sends CONNECT api.github.com:443 with its session token; keystile checks the session (else 407), and in a deny vault with no enabled service for the host and port answers 403 and logs it. keystile answers 200 Connection established and does TLS with a certificate from its own CA. The agent sends GET /user without a credential. keystile matches a service by host, port and path and adds its credential, connects to the upstream with TLS checked against the system trust store and the host name, and sends the request. The response is streamed back, and keystile writes a row in the request log."></a>
</figure>

## Authenticating to the proxy

The agent's proxy URL holds its session token and its vault:
`http://<session token>:<vault>@127.0.0.1:14322`. Clients send that user and
password as `Proxy-Authorization: Basic base64(token:vault)`. keystile also
accepts `Proxy-Authorization: Bearer <token>`.

The vault part is optional, because a session belongs to one vault. When it
is there, it must name that vault. With an
[agent token](/keystile/how-it-works/authentication/#agent-tokens) in place
of the session token, the vault part is required: it picks the vault, which
may differ from one request to the next.

## HTTPS

1. The client sends `CONNECT api.example.com:443`.
2. keystile reads the token from `Proxy-Authorization`, hashes it, and looks
   up a session that is not expired or revoked, and whose agent still has
   access to the vault. For an agent token, it looks up the token and the
   vault of `Proxy-Authorization` together, and the agent's access there.
   Otherwise it answers 407.
3. If no enabled service of the vault matches the host and port, whatever
   the path, and the vault's policy is `deny`, keystile answers 403. The
   body names the host and the vault, and keystile logs the refusal. TLS is
   not intercepted.
4. keystile answers `200 Connection established`. It then performs a TLS
   handshake as the server, with a certificate for `api.example.com` that its
   CA signs. The certificate is made on first use and cached in memory: an
   ECDSA P-256 key, valid for 7 days, with the host as `subjectAltName`.
   ALPN offers `http/1.1` only.
5. keystile reads HTTP/1.1 requests on the decrypted connection, one after
   another. It sets the `Host` header to the host and port of `CONNECT`. For
   each request, it:
   1. matches the services of the vault against the host, port and path.
      With no match, the vault's policy decides: `deny` answers 403, and
      `passthrough` forwards the request without credentials. A disabled
      service answers 403.
   2. decrypts the credentials that the service names, with the data key in
      memory. If an OAuth credential's access token is about to expire, it
      refreshes it first (see
      [OAuth credentials](/keystile/how-it-works/oauth-credentials/)).
   3. sets the header of the auth type, applies the substitutions, and
      removes hop-by-hop headers and `Proxy-Authorization`.
   4. resolves the upstream host, and connects with TLS to an address that
      it allows (see [The upstream](#the-upstream)).
   5. forwards the request, and streams the response back.
   6. writes a row in the [request log](/keystile/how-it-works/request-log/).

keystile refuses with 400, before step 1, a request with control characters
where it would forward them as they came: a method that is not a token, a
target (path and query) with a control character, a space or DEL, and a
header whose name is not a token or whose value has a control character other
than a tab. It also refuses a path with a backslash or a `#` (see
[Hosts and paths](/keystile/how-it-works/services/#hosts-and-paths)). Nothing
reaches the upstream.

A request has a body only when it has `Transfer-Encoding: chunked`, or a
`Content-Length` above 0, whatever its method. Any other
`Transfer-Encoding`, or a `Content-Length` that is not a plain number, gets
400.

keystile answers `Expect: 100-continue` itself, and does not send `Expect`
upstream. It drops the other informational responses from upstream (`100`,
`103`). If the response is a WebSocket upgrade (`101`), keystile relays
bytes in both directions from then on.

The limits on the size of headers and on time are in
[Limits on connections](/keystile/how-it-works/limits/).

## The upstream

keystile refuses upstream addresses in private, loopback, link-local and
metadata ranges, unless `--allow-private-upstream` lists them. It checks the
addresses that the name resolves to, not the name. So a name that resolves
to a refused address (DNS rebinding) is refused too.

The upstream certificate is checked against the system trust store and the
host name. A host that TLS cannot check as a name or as an IP address, such
as one whose last label is only digits, gets 502 without a connection.

keystile needs TLS 1.3, or TLS 1.2 with ECDHE, and RSA keys of at least 2048
bits in the upstream's certificate, its intermediates and its root. Any other
upstream gets 502, with the reason in the message and the request log. No
flag allows shorter keys. The same holds for OpenID Connect providers, token
endpoints and an HTTPS Web API. See
[ADR 048](https://github.com/getkeystile/keystile/blob/main/docs/adr/048-refuse-tls-keys-under-2048-bits.md).

## Messages that end early

A connection can close or be reset before the end of a message: before all
of its `Content-Length`, or before its last chunk. keystile does not pass
such a message on as a whole one.

- **The agent's request**: keystile closes the connection to the upstream
  and leaves the body incomplete there. When the service replaces
  placeholders in the body, keystile sends nothing upstream. The request
  gets 400, which the request log has even when the agent is no longer there
  to read it.
- **The upstream's response, in its status line or headers**: the agent gets
  502.
- **The upstream's response, in its body**: the agent already has the status,
  so keystile passes on what came and closes the connection. The body is
  then shorter than its `Content-Length`, or has no last chunk, which HTTP
  clients report: `curl` exits with 18. The
  [request log](/keystile/how-it-works/request-log/) says why in `error`.
- **The agent stops reading a response**: the request log has the status that
  was sent, and an error that begins with "writing to the agent failed".

A response with neither a `Content-Length` nor chunks has no other end than
that of its connection, so one that is cut short looks whole to the agent.
A chunk size that is not a number, or whose line ends in LF without CR, ends
the body as the last chunk does, in either direction.

## Plain HTTP

For plain HTTP, the client sends an absolute-form request, such as
`GET http://api.example.com/x`, to the proxy, with `Proxy-Authorization` on
each request. keystile applies step 5 without TLS, and sets the `Host`
header from the request target. Only services with a port other than 443
match plain HTTP.

The hop from the agent to the proxy is plain HTTP in both cases. See
[Keep the proxy on a trusted network](/keystile/deploy/network/).

## Revoking a session

keystile checks the session again for each request. So a session that is
revoked or expires stops working on open connections too, and new requests
and connections on it are refused. An agent token is checked again the same
way, with its vault.

A WebSocket connection is the exception. Once it is upgraded, keystile
relays bytes without looking at them, and the connection stays open until
either side closes it.

## The agent's environment

`keystile run` gives the agent this environment:

```
HTTPS_PROXY=http://<session token>:<vault>@127.0.0.1:14322
HTTP_PROXY=<same>
https_proxy, http_proxy=<same>
NO_PROXY, no_proxy=localhost,127.0.0.1,::1,<the Web API's host>
SSL_CERT_FILE, NIX_SSL_CERT_FILE, NODE_EXTRA_CA_CERTS, REQUESTS_CA_BUNDLE,
CURL_CA_BUNDLE, GIT_SSL_CAINFO, DENO_CERT=<path to the keystile CA certificate>
NODE_USE_ENV_PROXY=1
KEYSTILE_ENDPOINT=<the Web API's address>
```

`NIX_SSL_CERT_FILE` is there because the OpenSSL of nixpkgs reads it before
`SSL_CERT_FILE`.

The Web API's host, from `--endpoint`, is in `NO_PROXY` because the agent
calls the Web API itself, for `GET /api/v1/session` and for proposals. The
proxy would refuse it as a host that no service names.

:::note
A service on the Web API's host does not work under `keystile run`, on any
port. With most clients, this includes the host's subdomains. `NO_PROXY`
sends those requests directly, without credentials.
:::

For an HTTPS Web API, `keystile run` also sets `KEYSTILE_ENDPOINT_CA_FILE`
to the trust it started with. `keystile doctor` uses it only to call the Web
API, because `SSL_CERT_FILE` then names keystile's CA. See
[ADR 018](https://github.com/getkeystile/keystile/blob/main/docs/adr/018-pass-the-original-trust-to-doctor.md),
and, for how the command line checks the Web API's certificate,
[Command line](/keystile/reference/cli/#an-https-web-api).

## Errors from keystile

The errors that keystile itself returns to the agent are JSON, with a
header `X-Keystile-Error` that carries the code. So an agent can tell them
from the upstream's errors.

```json
{"error": "host_not_allowed", "message": "...", "host": "...", "vault": "..."}
```

When the vault takes proposals, `host_not_allowed` also has `proposals_url`.
See [Proposals](/keystile/how-it-works/proposals/#where-an-agent-proposes).
