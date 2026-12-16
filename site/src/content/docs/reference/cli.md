---
title: The command line for scripts and agents
sidebar:
  label: Command line
---

How `keystile` behaves when a script or an agent runs it. The commands and
their options are in `keystile <command> --help`. Why it is this way is in
[ADR 014](https://github.com/getkeystile/keystile/blob/main/docs/adr/014-json-output-and-exit-codes.md).

## Output

Every command but `server` takes `--json`. It prints one line of JSON on
standard output, and a line for people on standard error when it fails:

```json
{"ok": true, "data": {...}}
{"ok": false, "error": {"code": "input_required", "message": "...", "hint": "..."}}
```

`hint` (what to do) and `status` (the Web API's HTTP status) appear when
known. Read the whole object; ignore keys you do not know.

| Command | `data` |
|---|---|
| `init` | `data_dir`, or `database_url` (without its password) with PostgreSQL |
| `ca` | `pem`, or `path` with `-o` |
| `migrate-db` | `from` (the data directory), `to` (the URL without its password), `dry_run`, `tables` (the rows of each table, copied or to copy) |
| `run --print-env` | `session_id`, `expires_at`, `env` (the variables, by name) |
| `run-token create` | The run token as the Web API returns it; `token` is a secret, shown once. |
| `run-token list` | `items`, as the Web API returns them |
| `run-token revoke` | `id` |
| `doctor` | `side`, `failed`, `warnings`, `checks` (below) |
| `skills add` | `version`, `directories`, `skills` (`name`, `path`, `action`: `added`, `updated` or `unchanged`), for the skills named, or both |

`keystile run` leaves standard output to the command: with `--json`, its
own errors go to standard error, with `--print-env` too.

## Asking for input

`--json` and `--no-input` (or `KEYSTILE_NO_INPUT=1`) never ask on the
terminal. A password that is not given otherwise fails with
`input_required`, and `hint` names the ways to give it: a file
(`--master-password-file`, `--owner-password-file`), standard input
(`--password-stdin`) or the environment (`KEYSTILE_MASTER_PASSWORD`,
`KEYSTILE_OWNER_PASSWORD`, `KEYSTILE_TOKEN`).

## Doctor

`keystile doctor` checks the agent's side under `keystile run` (a session
token in `HTTPS_PROXY`), the server's side otherwise; `--agent` and
`--server` choose. It changes nothing, and prints no token, password or
credential. Each check is `{"id", "status", "message", "fix"?}`, with
`status` one of `pass`, `warn`, `fail` and `skip`. Why it does not fix
anything is in [ADR 016](https://github.com/getkeystile/keystile/blob/main/docs/adr/016-doctor-checks-and-does-not-fix.md).

| Side | Checks (`id`) |
|---|---|
| agent | `environment` (the variables of `keystile run`), `proxy` (it answers), `session` (`GET /api/v1/session` with `KEYSTILE_ENDPOINT`, trusting `KEYSTILE_ENDPOINT_CA_FILE` when it is set; it lists the hosts that the session reaches, and warns when every host is refused), `proposals` (where the agent can propose a service, or skipped when the vault takes no proposals), `ca` (`SSL_CERT_FILE` is keystile's CA), `tls` (a TLS handshake through the proxy with a service's host; no request is sent) |
| server | `data_dir` (exists, mode 0700; not with PostgreSQL), `database_tls` (PostgreSQL only: warns unless `sslmode=verify-full` for a server that is not local), `database` (opened read-only: the schema version, the data key; a PostgreSQL URL is shown without its password), `master_password` (only when given, as to `keystile server`), `ca` (expiry), `listen` and `proxy-listen` (free, or a keystile answers there), `proxy-exposed`, `oidc` and `public_url` (discovery, HTTPS) |

## An HTTPS Web API

The commands that call the Web API (`run`, `run-token`, `doctor`) check an
HTTPS endpoint's certificate with ocaml-tls
([ADR 019](https://github.com/getkeystile/keystile/blob/main/docs/adr/019-the-cli-calls-the-web-api-with-ocaml-tls.md)). They
trust the file in `SSL_CERT_FILE`, else the one in `NIX_SSL_CERT_FILE`, else
the system's store: the System and system root keychains on macOS, the
usual bundle under `/etc` on Linux. `SSL_CERT_FILE` wins when both are set;
`SSL_CERT_DIR` is not read, and an empty variable fails. The file in
`OCAML_EXTRA_CA_CERTS` is trusted too. Without either variable, the system's
store is found with `uname`, and on macOS with `security`; in a minimal
container without them, set `SSL_CERT_FILE`. A certificate that does not
verify fails with `unreachable` and a message that contains
`authentication failure`.

## Error codes and exit codes

| Exit | Codes |
|---|---|
| 0 | Success. |
| 1 | `unreachable` (no answer from the Web API, or an HTTPS endpoint whose host TLS cannot check as a name or an IP address), `io_error`, `skill_modified` (`skills add` found a skill that a person changed, and wrote nothing), `failed` (anything else; the message says what), and the Web API's codes (`bad_request`, `unauthorized`, `forbidden`, `not_found`, `conflict`, `invalid`, `too_many_attempts`, `internal`). |
| 2 | `usage` (the command line), `input_required`, `wrong_token_kind` (`KEYSTILE_TOKEN` holds another kind of token), `passwords_differ` (the two passwords typed at a prompt differ). |
| 3 | `keystile doctor` ran, and a check failed. The output is a success (`ok` is true): the checks are in `data`. |

`keystile run` exits with its command's status, so its own errors use 125;
126 when the command cannot run, 127 when it is not found
(`cannot_run`, `command_not_found`).

## Changes

Adding a key, a code or a command is not a breaking change. Removing or
renaming a key or a code, changing what one means, or changing an exit code
is: it gets a `!` in the commit title ([CONTRIBUTING.md](https://github.com/getkeystile/keystile/blob/main/CONTRIBUTING.md))
and a line in the release notes.
