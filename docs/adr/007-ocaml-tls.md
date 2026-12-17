# ADR 007: Use ocaml-tls for the proxy's TLS

- Status: Accepted
- Date: 2026-12-03

## Context

The proxy intercepts TLS with certificates that it generates, and connects to
upstreams with TLS.

## Decision

Use ocaml-tls (`tls`, `tls-lwt` 2.x) for both: it is pure OCaml, and takes
certificates as the `X509` values that keystile generates. The upstream trust
store is read with ca-certs.

## Alternatives

- OpenSSL (`lwt_ssl`), already pulled in by Dream: certificates go through PEM strings or C structures, errors are stringly typed, and system versions differ between platforms.

## Consequences

- It is less used than OpenSSL, with no hardware acceleration beyond what mirage-crypto has.
- It accepts RSA and Diffie-Hellman keys of 1024 bits; [ADR 048](048-refuse-tls-keys-under-2048-bits.md) refuses them where keystile is the client.
