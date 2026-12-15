---
title: Services
---

A service has:

- `host`: an exact host (`api.example.com`) or a wildcard of one label
  (`*.example.com`, which matches `a.example.com` but not `example.com` or
  `a.b.example.com`). Hosts are compared in lower case. Names that are not
  ASCII are refused (there is no IDNA conversion). IPv4 addresses are
  allowed as exact hosts; IPv6 addresses are refused.
- `port`: optional. Without it, only HTTPS on port 443 matches, so that a
  credential never goes out in plain HTTP by accident. With it, that port
  matches in HTTPS and in plain HTTP.
- `path_prefix`: optional, such as `/api/`. It matches on whole bytes of the
  path before the query, after percent-decoding of unreserved characters
  only. Servers resolve `.` and `..` segments
  and often merge empty ones, so `/api/../admin` would match `/api/` but
  reach `/admin`. The proxy therefore refuses, with 400, any request whose
  path has a `.` or `..` segment (also when percent-encoded) or an empty
  segment (`//`), and a path prefix cannot have them either.
- `auth`, one of:
  - `{"type": "bearer", "token": "KEY"}` sets `Authorization: Bearer <value>`.
  - `{"type": "basic", "username": "KEY", "password": "KEY"}`; `password` is
    optional.
  - `{"type": "api_key", "key": "KEY", "header": "X-Api-Key", "prefix": ""}`.
  - `{"type": "headers", "headers": {"X-Api-Key": "{{ KEY }}"}}`: templates
    with `{{ KEY }}` references.
  - `{"type": "none"}`: no header is set. The service only allows the host,
    and may still use substitutions.
- `substitutions`: a list of `{"key": "KEY", "placeholder": "__stripe_key__",
  "in": ["header", "query", "body"]}`. `in` defaults to `["header"]`. A
  placeholder is at least 4 characters of RFC 3986
  unreserved characters, contains `__` or a character outside
  `[A-Za-z0-9_]`, and is matched literally. Placeholders are replaced in
  one pass from left to right: where two start at the same place, the longer
  wins, and a value that was put in is never searched for placeholders. In the body, the value is
  encoded for the content type: form bodies are percent-encoded, JSON bodies
  are escaped as JSON string content, other text bodies are replaced as is,
  and compressed or multipart bodies are left unchanged. `Content-Length` is
  updated. Bodies over a limit (1 MiB by default) are not substituted and the
  request is refused with 413, so that a placeholder never leaks upstream by
  accident.
- `substitution_headers`: the headers where placeholders are replaced,
  compared case-insensitively, for example `["Authorization"]`.
- `substitution_query_params`: the query parameters where placeholders are
  replaced, compared as sent (case-sensitively). A parameter ends at `&`.
  Some servers also split at `;`, so a parameter with a placeholder and a `;`
  is refused.
  A substitution with `header` or `query` in `in` (also when `in` is left
  out) needs some names in the matching list, or writing the service is
  refused with 422. Services stored before this check still load, and still
  turn off and on in the Web UI; writing one with the API or Terraform needs
  the names first.
- `enabled`.

The agent chooses where to put a placeholder, and an upstream may show back
what it received: a 404 with the path, a header echoed for debugging, a value
that can be written and read again. So placeholders are replaced only in the
headers and query parameters that the service names, never in the path, and
both lists are empty by default. A request with a placeholder anywhere else in
the path, the query or the headers is refused with 400
(`placeholder_not_allowed`), so that the placeholder does not reach the
upstream either. Bodies are not checked: a placeholder in a body is replaced
only when the substitution has `body` in `in`. The risk remains for the places
that are allowed: an upstream that returns the value of a named header or
parameter, or a body that can be read back, shows the credential to the
agent. Name only places that the upstream does not show back, and prefer the
auth types, which set the header themselves.

When several services match a request, the most specific wins: an exact host
before a wildcard, a set port before no port, then the longest path prefix.
Two services with the same host, port and path prefix are rejected when they
are saved, so the order never decides.

Matching considers disabled services too. When the most specific service is
disabled, the request is refused with 403; it does not fall back to a less
specific service. Disabling a service therefore never gives a request
another service's credential.

Every credential that a service references must exist in its vault when the
service is saved; otherwise the API answers 422. Deleting a credential that a
service references is refused with 409.

The header that a service sets replaces any header of the same name that the
agent sent. The agent can therefore send a dummy value, such as
`Authorization: Bearer dummy`, as many SDKs require.

**Catalog.** `catalog/services.json`, embedded in the binary, holds templates
of services that put a static key in a fixed header on one exact host, each
with `title` and the provider's document on authentication (`docs_url`)
([ADR 031](https://github.com/getkeystile/keystile/blob/main/docs/adr/031-a-small-built-in-service-catalog.md)). A template only
fills the service form, or a body for the Web API (`GET /api/v1/catalog`); it
creates nothing, and the service it makes is checked like any other. A test
checks that the Web API takes every template.
