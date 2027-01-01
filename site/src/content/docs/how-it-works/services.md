---
title: Services
---

A service tells keystile which requests of an agent get which credential.
It names a host, and optionally a port and a path prefix, and says how to
add the credential: in a header, or by replacing a placeholder that the
agent sent. A request that no service matches is refused, unless the
vault's policy is `passthrough`.

For example, this service adds the credential `GITHUB_TOKEN` to every HTTPS
request to `api.github.com`, as `Authorization: Bearer <value>`:

```json
{"name": "github", "host": "api.github.com",
 "auth": {"type": "bearer", "token": "GITHUB_TOKEN"}}
```

## Which requests a service matches

- The host is exact, such as `api.example.com`, or a wildcard of one
  label: `*.example.com` matches `a.example.com`, but not `example.com` or
  `a.b.example.com`. IPv4 addresses are allowed as exact hosts.
- Without a port, or with port 443, a service matches HTTPS on port 443
  only, so that a credential never goes out in plain HTTP by accident. With
  another port, it matches that port in HTTPS and in plain HTTP, and the
  agent chooses which: set such a port only where you trust the network
  between keystile and the upstream.
- The path prefix is optional, such as `/api/`. To limit what a credential
  reaches, name the prefixes that you allow. Do not allow a wide prefix and
  disable a service inside it: a server can have more than one way to write
  a path, such as `/Admin/` for `/admin/`, and keystile knows only the one
  in the service.

When several services match, the most specific one wins: an exact host
before a wildcard, a set port before no port, then the longest path prefix.
keystile refuses to save two services with the same host, port and path
prefix, so the order in which they were made never decides.

A disabled service still matches. When the most specific service is
disabled, keystile refuses the request with 403 and does not fall back to a
less specific one. So disabling a service never sends its requests out with
another service's credential.

## How the credential is added

Most services set a header. The header replaces any header of the same name
that the agent sent, so the agent can send a dummy value, such as
`Authorization: Bearer dummy`, as many SDKs require.

| `auth.type` | Sets |
|---|---|
| `bearer` | `Authorization: Bearer <token>` |
| `basic` | `Authorization: Basic` with `username` and an optional `password` |
| `api_key` | the header `header`, with `prefix` before the value |
| `headers` | headers from templates, such as `{"X-Api-Key": "{{ KEY }}"}` |
| `none` | nothing: the service allows the host, and may still replace placeholders |

`token`, `username`, `password`, `key` and `{{ KEY }}` name credentials in
the same vault. keystile refuses to save a service whose credentials do not
exist (422), and to delete a credential that a service uses (409).

## Placeholders

Some APIs take the key somewhere other than a fixed header, such as in a
query parameter or in the body. For those, the agent sends a placeholder,
such as `__stripe_key__`, and keystile replaces it with the credential:

```json
"substitutions": [{"key": "STRIPE_KEY", "placeholder": "__stripe_key__", "in": ["query"]}],
"substitution_query_params": ["api_key"]
```

keystile replaces a placeholder only where the service allows it:

- in the headers listed in `substitution_headers`,
- in the query parameters listed in `substitution_query_params`,
- in the body, when `in` has `body`.

A placeholder anywhere else in the path, the query or the headers makes
keystile refuse the request with 400 (`placeholder_not_allowed`). Both lists
are empty by default.

### Why placeholders are limited

The agent chooses where a placeholder goes, and an upstream may show back
what it received: a 404 page with the path, a header echoed for debugging, a
field that can be written and read again. Any of these would hand the
credential to the agent. So keystile replaces placeholders only in the
places that you name, and refuses requests that put them anywhere else.

The risk remains in the places that you name. Name only headers and
parameters that the upstream does not show back, and prefer the auth types
above, which set the header themselves.

## Service templates

The service form in the Web UI can start from a template for a common API.
A template fills in the form, or gives a body for the Web API
(`GET /api/v1/catalog`). It creates nothing, and the service is checked like
any other.

## Reference

### Placeholders

- 4 characters or more, of `A-Z a-z 0-9 - . _ ~`, with at least one letter
  or digit.
- Contains `__`, `-`, `.` or `~`, so that it stands out.
- Matched literally, in one pass from left to right. Where two start at the
  same place, the longer wins. A value that was put in is never searched
  again.

### Substitution rules

- `in` defaults to `["header"]`. A substitution in `header` or `query` needs
  at least one name in `substitution_headers` or
  `substitution_query_params`, or saving the service fails with 422.
- Header names are compared without case. Query parameter names are
  compared as sent. A parameter ends at `&`, and a parameter with both a
  placeholder and a `;` is refused, because some servers split at `;`.
- In the body, the value is encoded for the content type: percent-encoded
  in a form, escaped in JSON, as is in other text. Compressed and multipart
  bodies are left unchanged. keystile updates `Content-Length`.
- A body over 1 MiB is not substituted, and the request is refused with 413,
  so that a placeholder never goes upstream.

### Hosts and paths

- Hosts are compared in lower case. Names that are not ASCII are refused
  (there is no IDNA conversion), and so are IPv6 addresses.
- A path prefix matches whole bytes of the path before the query, after
  decoding percent-encoded unreserved characters only.
- The proxy refuses with 400 any path with a `.` or `..` segment, also when
  percent-encoded, followed by path parameters (`..;`, `.;x`) or next to an
  encoded slash (`..%2Fx`), or with an
  empty segment (`//`). A path prefix cannot
  have them either. Servers resolve such segments, so `/api/../admin` would
  match `/api/` but reach `/admin`.
- The proxy also refuses with 400 a path with a `%` that two hex digits do
  not follow, such as `/a%zz` or `/%7%41`
  ([RFC 3986, section 2.1](https://www.rfc-editor.org/rfc/rfc3986#section-2.1)),
  and a path prefix cannot have one. Write a `%` as `%25`. Decoding around a
  stray `%` can make a new percent-encoding, so normalizing such a path
  twice would give two different paths.
- keystile checks a path prefix when it is written, and does not check it
  again when it reads it back; it only normalizes it, as it normalizes
  requests
  ([ADR 042](https://github.com/getkeystile/keystile/blob/main/docs/adr/042-refuse-malformed-percent-encoding-and-keep-stored-prefixes.md)).
  A prefix that an older version stored without normalizing it, such as
  `/%61dmin`, matches as `/admin`, as before. One that keeps a stray `%` or
  a `..` or `..;` segment stays, and a request that it would match is refused with
  400. `keystile doctor` lists both kinds: change or delete the service, or
  reject the pending proposal.
- Other percent-encoded characters, such as `%2F` (`/`), `%5C` (`\`) and
  `%40` (`@`), are matched and forwarded as they are. Some APIs need them:
  GitLab takes a project as `group%2Fproject`, npm a scoped package as
  `@scope%2Fpkg`. Many servers decode them, so the proxy refuses a path with
  400 when, decoded, it would belong to a more specific service than the one
  it matches. With the policy `passthrough`, it also refuses a path that
  matches no service but would match one decoded. `%2F` and `%5C` are read
  both as they are and as `/`. For example, next to a service for `/`, a
  service for `/@scope/` does not take `/@scope%2Fpkg` or `/%40scope/pkg`,
  and the service for `/` does not take them either. To allow
  `/@scope%2Fpkg`, add a service for `/@scope%2F` with the same host and
  port. See
  [ADR 050](https://github.com/getkeystile/keystile/blob/main/docs/adr/050-refuse-paths-that-change-service-when-decoded.md).
- A path prefix with `%2F` or `%5C` takes only the form in which it is
  written: `/@scope%2F` does not take `/@scope/pkg`, and `/a%2Fb/` takes
  neither `/a%2Fb%2Fx` nor `/a/b/x`. A less specific service, such as one for
  `/`, takes the other forms. With `/@scope%2F` disabled, they get 400
  instead, and so do npm's downloads from `/@scope/pkg/-/`; to allow them, add
  a service for `/@scope/` with the same host and port. See
  [ADR 053](https://github.com/getkeystile/keystile/blob/main/docs/adr/053-read-encoded-slashes-in-a-disabled-prefix-as-slashes.md).
- keystile decodes a path once to compare it. If it is decoded more than once
  on its way, such as by a proxy and then by the upstream, a path that is
  encoded twice, such as `/public/%252E%252E/admin`, can get past a path
  prefix or a disabled service. For such an upstream, limit what the
  credential itself may do.
- The proxy also refuses with 400 a request whose path has a backslash
  (`\`), which some servers read as `/`, or a `#`, which starts a fragment.
  Write them as `%5C` and `%23`.
