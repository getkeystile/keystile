---
title: Components
---

```
                  +------------------------------ keystile server ---------------------------+
 agent process    |                                                                          |
 HTTPS_PROXY=...  |  proxy listener (:14322)                   API/UI listener (:14321)       |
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
 browser / CLI / Terraform  ------------------------------------------------> API/UI listener
```

One process, `keystile server`, runs both listeners. The API and UI listen on
`127.0.0.1:14321` and the proxy on `127.0.0.1:14322` by default. Both
addresses can be changed, and the proxy can be turned off. Proxy URLs name
the proxy's address, with loopback for `0.0.0.0` and `::`, or the address
given with `--proxy-public-address`.

The OCaml code is split into libraries under `lib/`, so that the parts with
the rules can be tested without sockets or a database:

| Library | Contents |
|---|---|
| `keystile.core` | Types of the domain, host patterns and matching, substitution, the decision for a request. No I/O. |
| `keystile.crypto` | Key derivation, the data key, AES-GCM, tokens, password hashes. |
| `keystile.store` | Schema, migrations, queries. |
| `keystile.ca` | The CA, issuing and caching leaf certificates. |
| `keystile.proxy` | The proxy listener and the forwarding of requests. |
| `keystile.http_client` | keystile's own HTTP requests (to an OpenID Connect provider, to a token endpoint): HTTP/1.1 over ocaml-tls, with a check of the addresses it connects to. |
| `keystile.oidc` | Logging in with an OpenID Connect provider: discovery, keys, the checks of ID tokens. |
| `keystile.oauth` | Refreshing the access token of an OAuth credential at its token endpoint. |
| `keystile.web` | Web API and Web UI on Dream. |
| `keystile.server` | `keystile server`: starts both listeners and trims the request log and the record of changes. |
| `keystile` | The version. |
| `keystile.skills` | The agent skills in `skills/`, embedded for `keystile skills add`. |
| `keystile.catalog` | The service templates of `catalog/services.json`, embedded and checked as services. |
| `bin/` | The `keystile` command (cmdliner). With `--json`, each command prints its result or error as JSON ([Command line](/keystile/reference/cli/)). `keystile doctor` checks the agent's or the server's setup. |
