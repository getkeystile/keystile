# ADR 051: Compute scrypt with OpenSSL, one password at a time

- Status: Accepted
- Date: 2026-12-30

## Context

The proxy and the Web API share one event loop. scrypt from `kdf` ([ADR 010](010-scrypt-and-mirage-crypto.md)) is OCaml code that holds the runtime's lock, even in a thread, so the proxy waited while a password was checked.

## Decision

A C stub of `lib/crypto` calls OpenSSL's scrypt, the same function, without the runtime's lock. `lib/web/scrypt_slot.ml` runs it in a thread, one at a time, because each computation takes 128 MiB. Changing the master password still computes on the event loop: only owners do it, rarely, and waiting between reading and writing the wrapped key would leave more time for a second change to overwrite the first.

## Alternatives

- One at a time, still with `kdf`: the proxy waits less, but still waits.
- `kdf` in a domain of its own: slower logins, and the garbage collector stops both domains together.
- `kdf` changed to yield as it computes: keystile would keep its own scrypt.
- `kdf` in another process: a hidden command, and a child that inherits the server's sockets.
- Two at a time: logins are faster, but take twice the memory.
- Argon2id, in OpenSSL since 3.2: the stored hashes would still need scrypt. It is a decision of its own.

## Consequences

- keystile has C of its own, about 70 lines, which can break memory safety. CodeQL does not read it ([ADR 040](040-scan-go-and-the-workflows-with-codeql.md)); the tests compare it with `kdf`, now used only there, and [a change to it is run with sanitizers](../../CONTRIBUTING.md#the-c-code), by hand.
- No new library: Dream already brings OpenSSL. A fix to its scrypt now matters to keystile's passwords.
- Logins at the same time wait for each other.
