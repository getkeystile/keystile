# ADR 018: Pass the trust that keystile run started with, for doctor's Web API calls

- Status: Accepted
- Date: 2026-12-10

## Context

Under `keystile run`, `SSL_CERT_FILE` and `NIX_SSL_CERT_FILE` trust only
keystile's CA, so `keystile doctor` cannot verify an HTTPS Web API and
cannot check the session.

## Decision

For an `https://` endpoint, `keystile run` passes the trust it started with
in `KEYSTILE_ENDPOINT_CA_FILE`: the file in `SSL_CERT_FILE`, else in
`NIX_SSL_CERT_FILE`, else the system's trust written to a temporary file.
`keystile doctor` uses it only for its Web API calls, through ocaml-tls; the
proxy's trust stays keystile's CA.

## Alternatives

- Adding keystile's CA to the system trust: the command would trust other hosts that keystile does not intercept, and would need root.
- OpenSSL with a context of its own: `ssl` would be a new direct dependency; conduit reads the trust once, at start.

## Consequences

- doctor checks an HTTPS Web API from under `keystile run`; without the variable it asks a person, as before.
- The variable is not secret: it names public CA certificates, which the agent could read anyway, and gives no way around the proxy.
