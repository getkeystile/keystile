# ADR 010: Use scrypt and mirage-crypto for keys and passwords

- Status: Accepted; `kdf` replaced by OpenSSL in [051](051-compute-scrypt-with-openssl-one-at-a-time.md)
- Date: 2026-12-03

## Context

keystile derives a key from the master password, hashes the passwords of
owners, and encrypts credentials and the CA key.

## Decision

Hash with scrypt from `kdf`: memory-hard, accepted by OWASP as an alternative
to Argon2id, and pure OCaml, with no C library to install. Encrypt with
AES-256-GCM from mirage-crypto, and hash tokens with SHA-256 from digestif.

## Alternatives

- Argon2id: needs the C library `libargon2` on every system that builds keystile, and the bindings see few releases.

## Consequences

- scrypt is not OWASP's first choice.
- The parameters are stored with every hash and with the wrapped key, so they can be raised, or the function changed, later.
