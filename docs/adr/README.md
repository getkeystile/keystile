# Architecture decision records

Why keystile is built the way it is. How it works is in
[How keystile works](https://getkeystile.github.io/keystile/how-it-works/). A new record copies
[template.md](template.md) and takes the next number; Status is Proposed,
Accepted, or Superseded by the record that replaces it.

| ID | Title | Status | Summary |
|---|---|---|---|
| [001](001-scope-of-the-first-version.md) | Limit the scope of the first version | Accepted; OAuth added by [027](027-oauth-credentials-refreshed-when-used.md), proposals by [030](030-agents-propose-and-people-approve-in-the-web-ui.md) | Without proposals, OAuth, reading values back or an admin CLI. |
| [002](002-nix-flake-development-environment.md) | Take the whole development environment from the Nix flake | Accepted | Local builds and CI use the same pinned versions. |
| [003](003-tla-plus-for-the-proxy-rules.md) | Specify the proxy's rules in TLA+ | Accepted | TLC checks how owners' changes interleave with requests. |
| [004](004-lwt.md) | Use Lwt for concurrency | Accepted | Dream is built on Lwt. |
| [005](005-dream-dream-html-and-htmx.md) | Serve the Web API and UI with Dream, dream-html and htmx | Accepted; dream-html replaced by [033](033-write-the-ui-html-with-a-module-of-its-own.md) | Typed HTML rendered on the server, htmx 2 embedded in the binary. |
| [006](006-cohttp-lwt-in-the-proxy.md) | Use cohttp-lwt for HTTP inside the proxy | Accepted | It works on keystile's own TLS sessions. |
| [007](007-ocaml-tls.md) | Use ocaml-tls for the proxy's TLS | Accepted | Pure OCaml, and takes the certificates that keystile generates. |
| [008](008-x509-and-ecdsa-p256.md) | Create certificates with x509 and ECDSA P-256 keys | Accepted | Every TLS client accepts P-256. |
| [009](009-sqlite-through-caqti.md) | Store the data in SQLite, through caqti | Accepted; PostgreSQL added by [024](024-support-postgresql-besides-sqlite.md) | One instance fits a person or a small team. |
| [010](010-scrypt-and-mirage-crypto.md) | Use scrypt and mirage-crypto for keys and passwords | Accepted | scrypt needs no C library, unlike Argon2id. |
| [011](011-release-the-provider-from-its-own-repository.md) | Release the Terraform provider from a repository of its own | Accepted | The registries want `terraform-provider-keystile` tagged `vX.Y.Z`. |
| [012](012-attest-images-with-github.md) | Attest the container images with GitHub, not cosign | Accepted | cosign 3.1.3 in nixpkgs had advisories fixed only in 3.1.6; attestations need a public repository on GitHub Free, Pro and Team. |
| [013](013-log-in-with-openid-connect.md) | Log in to the Web UI with OpenID Connect, checking ID tokens in keystile | Accepted | One provider by discovery, next to passwords; identities link to existing users; RS256 and ES256 checked with mirage-crypto, not `jose` or `oidc`. |
| [014](014-json-output-and-exit-codes.md) | Promise a JSON form for the command line's results, with keystile's own exit codes | Accepted | `--json` prints `ok` and `data` or `error`, without prompts; exit codes 0, 1, 2, and 125 to 127 in `keystile run`. |
| [015](015-ship-agent-skills-in-the-binary.md) | Keep the agent skills in the repository, and ship them in the binary | Accepted | `keystile-agent` and `keystile-setup` in `skills/`, embedded; `keystile skills add` writes them with a version and a hash, and keeps changed ones. |
| [016](016-doctor-checks-and-does-not-fix.md) | Check the setup with keystile doctor, without fixing it | Accepted | Agent or server side, read-only, no secrets printed, exit 3 on a failed check; `keystile run` passes `KEYSTILE_ENDPOINT`. |
| [017](017-llms-txt-in-the-repository.md) | Put llms.txt at the root of the repository, not on the server | Accepted; `llms-full.txt` on the site by [035](035-publish-the-documents-as-a-starlight-site.md) | An index of the documents and skills as raw Markdown links, checked by a test; no copies per page, no `llms-full.txt`. |
| [018](018-pass-the-original-trust-to-doctor.md) | Pass the trust that keystile run started with, for doctor's Web API calls | Accepted | `KEYSTILE_ENDPOINT_CA_FILE` for an HTTPS Web API: the original `SSL_CERT_FILE` or `NIX_SSL_CERT_FILE`, or the system's trust; not secret. |
| [019](019-the-cli-calls-the-web-api-with-ocaml-tls.md) | Call the Web API from the command line with ocaml-tls and ca-certs | Accepted | One client for `run`, `run-token` and `doctor`; the trust is read as the proxy reads it, so public CAs verify without `SSL_CERT_FILE`. |
| [020](020-release-static-binaries-built-with-nix.md) | Release static binaries built with Nix | Accepted | OpenSSL, GMP, SQLite and libev linked statically (musl on Linux), as `keystile_<version>_<os>_<arch>.tar.gz` with checksums and attestations; no macOS on Intel. |
| [021](021-reject-unknown-fields.md) | Refuse unknown fields in the Web API's JSON bodies | Accepted | Every route lists the keys it reads; any other key, at any depth, is 422 (`unknown field: <key>`). |
| [022](022-trust-x-forwarded-for-only-from-named-proxies.md) | Read the client's address from X-Forwarded-For only from named proxies | Accepted | `--trusted-proxy` names them; the header is read from the right, past trusted addresses, and ignored from anyone else. |
| [023](023-serve-the-web-api-on-a-unix-socket.md) | Serve the Web API on a Unix socket for a reverse proxy on the same machine | Accepted | `--listen-socket`, mode 0660 with `--listen-socket-group`; its `X-Forwarded-For` is read without `--trusted-proxy`; TCP stays. |
| [024](024-support-postgresql-besides-sqlite.md) | Support PostgreSQL besides SQLite | Accepted | A URL from a file or `KEYSTILE_DATABASE_URL`; a second list of migrations with the same versions; write transactions behind one advisory lock. |
| [025](025-roles-per-instance-and-per-vault.md) | Give users a role on the instance and on each vault | Accepted | `owner`, `member`, `no-access` on the instance; `admin`, `member`, `proxy` on a vault; owners join a vault to see inside; agents are not users. |
| [026](026-record-administrative-changes.md) | Record every change, in the transaction that makes it | Accepted | Each write records who made it and the changed fields, never values; owners and a vault's admins read it. |
| [027](027-oauth-credentials-refreshed-when-used.md) | Refresh OAuth credentials in the proxy, when they are used | Accepted | A pasted refresh token; refreshed within 5 minutes of expiry, under a lease in the database; only the status and error code of a failure are kept. |
| [028](028-run-several-servers-on-one-postgresql.md) | Run several servers on one PostgreSQL database | Accepted | Waiting OpenID Connect logins in the database, sealed; limits on failed logins and connections, leaf certificates and the provider's keys stay per server. |
| [029](029-connect-oauth-credentials-with-urls-the-owner-gives.md) | Connect OAuth credentials with URLs that the owner gives | Accepted | Authorization code with PKCE from the Web UI, with `--public-url`; no list of providers; the flow sealed in the database and taken once. |
| [030](030-agents-propose-and-people-approve-in-the-web-ui.md) | Let agents propose services, and people approve them in the Web UI | Accepted | An agent's session sends services and empty credential slots, never values; a vault member approves in the Web UI, without approval tokens; 24 hours, 5 waiting per agent and 20 per vault; on by default. |
| [031](031-a-small-built-in-service-catalog.md) | Ship a small catalog of service templates | Accepted | `catalog/services.json`, embedded: a static key in a fixed header on one host, with the provider's document; fills the form or `GET /api/v1/catalog`, creates nothing; at most 30. |
| [032](032-build-the-image-from-the-static-binary.md) | Build the container image from the static binary | Accepted | The image holds the Linux binary of the archives, the CA certificates and the licenses; one `THIRD_PARTY_LICENSES`, made from the sources, covers both. |
| [033](033-write-the-ui-html-with-a-module-of-its-own.md) | Write the Web UI's HTML with a module of keystile's own | Accepted | dream-html and pure-html are GPL; `lib/web/html.ml` has only what the UI uses, and escapes text, attributes and URLs. |
| [034](034-publish-the-image-on-ghcr-only.md) | Publish the container image on ghcr.io only | Accepted | A Docker Hub organization needs a paid plan; ghcr.io is free for public images and takes `GITHUB_TOKEN`. |
| [035](035-publish-the-documents-as-a-starlight-site.md) | Publish the documents for users and operators as a Starlight site | Accepted | Pages in `site/src/content/docs/`, built with Astro and Starlight and published by GitHub Pages; `docs/` keeps what contributors read; the site serves `llms.txt` and `llms-full.txt` too. |
| [036](036-cache-the-linux-release-build-on-cachix.md) | Cache the Linux release build on Cachix | Accepted | The public cache `getkeystile`, written only by runs on main and on tags; pull requests read it. |
