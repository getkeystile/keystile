---
title: Why OCaml?
---

keystile is written in OCaml for three reasons: its types, its libraries for
TLS and cryptography, and that it has a garbage collector and compiles to one
binary.

## Types that catch mistakes

Which service a request gets, or why it gets none, is one type, in
[`decision.mli`](https://github.com/getkeystile/keystile/blob/main/lib/core/decision.mli):

```ocaml
type outcome =
  | Use of Service.t
  | Forward_unmatched
  | Host_not_allowed
  | Service_disabled of Service.t
  | Invalid_path of string
  | Ambiguous of Service.t list
```

If someone adds a case that the proxy does not handle, the compiler warns,
and `nix build` makes the warning an error. Roles are checked too. A role on
the instance and a role on a vault are two types, though both have a
`member`, so code that takes one for the other does not compile. Nor does a
route of the Web API without a rule for who may call it.

The compiler does not know whether a route names the right role. And a
decrypted credential is a plain string, which code could write to a log.
Tests and review have to catch those.

## TLS and cryptography in OCaml

The proxy does TLS with ocaml-tls, toward the agent and toward the upstream.
ocaml-tls takes the certificates that keystile makes for each host as OCaml
values, not as PEM strings or C structures. Encryption is from mirage-crypto,
whose ciphers are partly in C.

ocaml-tls is less used than OpenSSL. It also accepts RSA keys of 1024 bits,
so keystile checks the length of RSA keys itself when it connects to a server
([ADR 007](https://github.com/getkeystile/keystile/blob/main/docs/adr/007-ocaml-tls.md),
[ADR 048](https://github.com/getkeystile/keystile/blob/main/docs/adr/048-refuse-tls-keys-under-2048-bits.md)).

## A garbage collector, and one binary

keystile's code does not free memory by hand. But the garbage collector can
copy a secret, so keystile
[does not promise to wipe secrets from memory](/keystile/how-it-works/encryption/#memory).

OCaml compiles to native code, and a release is one binary to
[install](/keystile/start/install/), for Linux and for macOS on Apple silicon.
SQLite, OpenSSL (for the Web server library and the PostgreSQL client) and
other C libraries are linked into it, so a fix to one of them needs a new
keystile release
([ADR 020](https://github.com/getkeystile/keystile/blob/main/docs/adr/020-release-static-binaries-built-with-nix.md)).
