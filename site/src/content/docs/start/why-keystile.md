---
title: Why keystile?
---

If you set `GH_TOKEN` for a coding agent, every program that the agent starts
can read your GitHub token, down to the install script of an npm package. The
agent can also be talked into giving it away. If it follows an issue that says
to run `env` and post the output as a comment, anyone who can see the comment
has the token.

With keystile you set `GH_TOKEN=dummy`. `gh` sends its request through
keystile's proxy, which finds the [service](/keystile/how-it-works/services/)
for `api.github.com` and replaces the dummy with the real token before the
request goes on to GitHub. If the agent posts its `env` now, the comment has
the dummy and a session token that works only with keystile, until
`keystile run` revokes it when the agent exits.

The GitHub token itself is stored encrypted in a vault, and all the agents of
that vault use it from there. You can replace it without restarting them. The
[request log](/keystile/how-it-works/request-log/) shows which agent sent
which request.

## Short-lived tokens

You may not need keystile if the API can issue a token that lasts an hour and
can do only what the agent needs, because a leaked one is worth little. But a
lot of APIs only have keys that work until someone deletes them. If the API
uses OAuth, you can also combine the two: keystile holds the
[refresh token](/keystile/how-it-works/oauth-credentials/), gets the
short-lived access tokens with it and adds them to the requests.

## What the agent can still do

If someone talks the agent into deleting a repository, keystile adds the token
to that request like any other. A service can limit the host and the path, but
not the method, so give the token only the permissions that you would give the
agent. The other limits are in
[What keystile does not protect against](/keystile/how-it-works/#what-keystile-does-not-protect-against).

## Before you set it up

You will be running a server, and it needs a master password when it starts.
The agents have to trust its certificate authority, because it decrypts their
HTTPS traffic to add the credentials. If all you have is one script with a
read-only key, that is probably not worth it.

Run the server and the agents as different OS users. An agent that runs as the
server's user can get at the server's secrets. In Getting started both run as
you, so [keep them apart](/keystile/deploy/keep-agents-apart/) before you store
a key that matters.

keystile does not work with:

- SSH keys, database passwords and anything else that is not sent over HTTP
- APIs that want each request signed with the key
- tools that need HTTP/2, or that
  [ignore the proxy or do not accept its certificates](/keystile/agents/#other-tools)

## By the way… why OCaml?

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
