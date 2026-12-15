# ADR 019: Call the Web API from the command line with ocaml-tls and ca-certs

- Status: Accepted
- Date: 2026-12-11

## Context

The command line called the Web API through cohttp-lwt-unix and conduit's
OpenSSL, which trusts OpenSSL's built-in paths. Nix's OpenSSL finds no
certificates there on macOS or most Linux systems, so a Web API with a
certificate from a public CA failed unless `SSL_CERT_FILE` was set.

## Decision

Call the Web API with ocaml-tls and the trust from ca-certs, as the proxy
does ([ADR 007](007-ocaml-tls.md)), and read and write HTTP with cohttp-lwt
on those channels ([ADR 006](006-cohttp-lwt-in-the-proxy.md)). doctor's
calls with `KEYSTILE_ENDPOINT_CA_FILE` ([ADR 018](018-pass-the-original-trust-to-doctor.md))
use the same client with that file.

## Alternatives

- An OpenSSL context of keystile's own that loads well-known bundle files: `ssl` would be a direct dependency, and the macOS keychain would not be read.
- conduit built with its ocaml-tls backend: the flake would rebuild conduit, and opam builds would differ.

## Consequences

- No trust variable is needed for a public CA; the macOS System keychains are trusted.
- `SSL_CERT_FILE` wins over `NIX_SSL_CERT_FILE` when both are set, and `SSL_CERT_DIR` is not read.
- The command line no longer depends on conduit-lwt and conduit-lwt-unix directly.
