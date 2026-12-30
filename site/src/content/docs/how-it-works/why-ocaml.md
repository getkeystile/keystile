---
title: Why OCaml?
---

The code that decides whether a request gets a credential returns a value of
this type, from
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

Only `Use` adds a credential. If we add a seventh case and forget to handle it
in the proxy, `nix build` fails and the error shows the missing case. We chose
OCaml to have the compiler find mistakes like this one. It also keeps two kinds
of role apart: a user can be a `member` of the whole instance or of one vault,
and if we pass the role on the instance to code that checks the role on the
vault, that does not compile.

OCaml also has a TLS library of its own, ocaml-tls, which the proxy uses toward
the agent and toward the upstream. keystile makes a certificate for each host
that an agent connects to, and ocaml-tls takes it as the OCaml value that it
already is, with no PEM to write and parse again
([ADR 007](https://github.com/getkeystile/keystile/blob/main/docs/adr/007-ocaml-tls.md)).
The stored credentials are encrypted with mirage-crypto, which ocaml-tls is
built on.

The garbage collector takes care of memory, and OCaml still compiles to a
native binary, so there is one file to [install](/keystile/start/install/).
That file has some C in it too, such as SQLite and OpenSSL. A security fix in
one of those reaches you as a new release of keystile.
