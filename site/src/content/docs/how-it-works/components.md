---
title: Components
---

For contributors: this page shows the process and the libraries that make
up keystile. keystile is one process, `keystile server`, with two
listeners. Agents send their traffic through the proxy. People, the command
line and Terraform use the Web listener, which serves the Web UI and the
Web API.

```
                  +------------------------------ keystile server ---------------------------+
 agent process    |                                                                          |
 HTTPS_PROXY=...  |  proxy listener (:14322)                   Web listener (:14321)          |
 ---------------->|   CONNECT / absolute-form HTTP               Dream: Web API, Web UI       |
                  |   -> session check                           -> users, API tokens        |
                  |   -> TLS interception (CA)                                               |
                  |   -> service match, injection                                            |
                  |   -> upstream (TLS client)  ---------------------------------------> APIs |
                  |                                                                          |
                  |  core (pure): host patterns, service matching, substitution, policies    |
                  |  crypto: data key, credential encryption, tokens, password hashes        |
                  |  store: SQLite or PostgreSQL through caqti, migrations                   |
                  +--------------------------------------------------------------------------+
 browser / CLI / Terraform  ------------------------------------------------> Web listener
```

By default, the Web listener is on `127.0.0.1:14321` and the proxy on
`127.0.0.1:14322`. Both addresses can be changed, and the proxy can be
turned off. See [Deploy keystile](/keystile/deploy/).

The proxy URL that keystile gives an agent, in `HTTPS_PROXY`, names the
proxy's address. It names loopback when the proxy listens on `0.0.0.0` or
`::`, and the address given with `--proxy-public-address` when there is
one.

The OCaml code is split into libraries under `lib/`, so that the parts with
the rules can be tested without sockets or a database:

| Library | Contents |
|---|---|
| `keystile.core` | Types of the domain, host patterns and matching, substitution, the decision for a request. No I/O. |
| `keystile.crypto` | Key derivation, the data key, AES-GCM, tokens, password hashes. |
| `keystile.store` | Schema, migrations, queries. |
| `keystile.ca` | The CA, issuing and caching leaf certificates. |
| `keystile.proxy` | The proxy listener and the forwarding of requests. |
| `keystile.http_client` | keystile's own HTTP requests (to an OpenID Connect provider, to a token endpoint): HTTP/1.1 over ocaml-tls, with a check of the addresses it connects to; and the TLS configuration of every connection that keystile opens. |
| `keystile.oidc` | Logging in with an OpenID Connect provider: discovery, keys, the checks of ID tokens. |
| `keystile.oauth` | Refreshing the access token of an OAuth credential at its token endpoint. |
| `keystile.web` | Web API and Web UI on Dream. |
| `keystile.server` | `keystile server`: starts both listeners and trims the request log and the record of changes. |
| `keystile` | The version. |
| `keystile.skills` | The agent skills in `skills/`, embedded for `keystile skills add`. |
| `keystile.catalog` | The service templates of `catalog/services.json`, embedded and checked as services. |
| `bin/` | The `keystile` command (cmdliner). With `--json`, each command prints its result or error as JSON ([Command line](/keystile/reference/cli/)). `keystile doctor` checks the agent's or the server's setup. |
