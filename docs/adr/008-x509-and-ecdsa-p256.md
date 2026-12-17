# ADR 008: Create certificates with x509 and ECDSA P-256 keys

- Status: Accepted
- Date: 2026-12-03

## Context

keystile creates its CA and signs a leaf certificate for each host that the
proxy intercepts.

## Decision

x509 creates the CA and signs the leaf certificates; keys are ECDSA P-256
from mirage-crypto-ec, which every TLS client accepts.

## Alternatives

- Ed25519 keys: not accepted by all clients for certificates.
- Another certificate library: there is no serious alternative to x509 in OCaml.
- Calling the `openssl` command: adds a runtime dependency and a process per host.

## Consequences

- The certificates are `X509` values, which ocaml-tls takes directly ([ADR 007](007-ocaml-tls.md)).
- The keys of the servers that keystile connects to are checked in [ADR 048](048-refuse-tls-keys-under-2048-bits.md).
