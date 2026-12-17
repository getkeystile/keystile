# ADR 043: Refuse control characters in what the proxy forwards as it came

- Status: Accepted
- Date: 2026-12-17

## Context

The proxy writes the agent's method, target and header values upstream as
cohttp read them. cohttp reads a method and a target up to the next space and
a header value up to the next CR, and writes them back without a check, so a
tab or a bare LF in them reached an upstream that may end a line at a bare LF.

## Decision

Before matching a service, refuse with 400 a method that is not a token, a
target with a control character, a space or DEL, and a header whose name is
not a token or whose value has a control character other than a tab
(`Request_syntax` in `lib/core/`). A backslash in the path is refused there
too, since some servers read it as `/`; `%5C` is forwarded. One check in the proxy's `forward` covers
requests in a tunnel and in absolute form.

## Alternatives

- Percent-encode the bytes, or replace them with a space: the upstream would see a request other than the one the agent sent and keystile matched.
- Check only the path in `Path.check`: the method and the header values stay open, and `Path.check` also checks stored path prefixes, which must keep loading.
- Rely on the upstream to refuse a bare LF: RFC 9112 lets it accept one, and Go's `net/http` and Python's `http.server` do.

## Consequences

- An agent that sends such a request gets 400 `bad_request`; none of these bytes is valid HTTP.
- The request log writes control characters in the method and path as `%XX`.
- Bytes from 0x80 up (`obs-text`) in header values are still forwarded.
