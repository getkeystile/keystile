# ADR 050: Refuse a path that would change its service when decoded

- Status: Accepted; extended to the prefixes of disabled services by [053](053-read-encoded-slashes-in-a-disabled-prefix-as-slashes.md)
- Date: 2026-12-29

## Context

Whether `%2F` in a path is part of a name, as in GitLab's `group%2Fproject`, or a separator depends on the upstream, and so does whether `%40` is the same as `@` ([RFC 3986, section 2.2](https://www.rfc-editor.org/rfc/rfc3986#section-2.2)). keystile cannot tell which. [ADR 042](042-refuse-malformed-percent-encoding-and-keep-stored-prefixes.md) and [ADR 043](043-refuse-control-characters-in-what-the-proxy-forwards.md) do not say what they mean for a service.

## Decision

All readings must agree. A path with a `.` or `..` next to `%2F` or `%5C` is refused, as next to `/`. A path that, decoded once, is in a more specific service than the one it matches as it is gets 400, with the name of that service; so does one that matches no service, when the policy is `passthrough`. `%2F` and `%5C` are read both as they are and as `/`, and prefixes are decoded and compared by their length in the same way. Other paths are matched and forwarded as they are. A `#` in the path is refused too.

## Alternatives

- Refuse every `%2F`: GitLab, npm and Google Search Console need it.
- Always match `%2F` as `/`: an upstream that keeps it in a name would get another service's credential.
- Match `%40` as `@`: an upstream that tells them apart would get another service's credential.
- A setting per service: the owner would have to know how the upstream reads a path.

## Consequences

- A vault with services for `/` and `/@scope/` needs one for `/@scope%2F` too, or npm's `/@scope%2Fpkg` gets 400.
- A client that sends `/%40scope/` next to a service for `/@scope/` gets 400 too, until a service names it that way.
- A path that no service matches still gets 403 with the policy `deny`.
- Other ways to write a path, such as upper case, are the upstream's own: [Services](https://getkeystile.github.io/keystile/how-it-works/services/#which-requests-a-service-matches) says to name what is allowed.
