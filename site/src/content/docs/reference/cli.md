---
title: The command line for scripts and agents
sidebar:
  label: Command line
---

This page describes how `keystile` behaves when a script or an agent runs
it: its JSON output, its exit codes, and how it asks for input. For the
options of a command, run `keystile <command> --help`. For the reasons, see
[ADR 014](https://github.com/getkeystile/keystile/blob/main/docs/adr/014-json-output-and-exit-codes.md).

## Commands

| Command | What it does |
|---|---|
| `keystile init` | Creates the database, the data key, the CA and the first owner. |
| `keystile server` | Runs the Web listener and the proxy. |
| `keystile run` | Runs a command with a new session and the proxy environment, and revokes the session when the command exits. |
| `keystile run-token` | Creates, lists and revokes run tokens for `keystile run`. |
| `keystile ca` | Prints the CA certificate, for agents that do not run under `keystile run`. |
| `keystile doctor` | Checks the setup, and says how to fix what is wrong. |
| `keystile skills add` | Adds keystile's agent skills to a project. |
| `keystile migrate-db` | Copies the SQLite database into an empty PostgreSQL database. |

## Output

Every command but `server` takes `--json`. It prints one line of JSON on
standard output, and a line for people on standard error when it fails:

```json
{"ok": true, "data": {...}}
{"ok": false, "error": {"code": "input_required", "message": "...", "hint": "..."}}
```

`hint` (what to do) and `status` (the Web API's HTTP status) appear when
known. Read the whole object, and ignore the keys that you do not know.

| Command | `data` |
|---|---|
| `init` | `data_dir`, or `database_url` (without its password) with PostgreSQL |
| `ca` | `pem`, or `path` with `-o` |
| `migrate-db` | `from` (the data directory), `to` (the URL without its password), `dry_run`, `tables` (the rows of each table, copied or to copy) |
| `run --print-env` | `session_id`, `expires_at`, `env` (the variables, by name) |
| `run-token create` | The run token as the Web API returns it. `token` is a secret, shown once. |
| `run-token list` | `items`, as the Web API returns them |
| `run-token revoke` | `id` |
| `doctor` | `side`, `failed`, `warnings`, `checks` (below) |
| `skills add` | `version`, `directories`, `skills` (`name`, `path`, `action`: `added`, `updated` or `unchanged`), one entry for each skill written, both when none is named |

`keystile run` leaves standard output to the command, so with `--json` its
own errors go to standard error. With `--print-env`, the variables go to
standard output, and errors still go to standard error.

## Asking for input

With `--json` or `--no-input` (or `KEYSTILE_NO_INPUT=1`), `keystile` never
asks on the terminal. A password or a token that is not given another way
fails with `input_required`. `hint` names the ways to give it:

- a file: `--master-password-file` or `--owner-password-file`,
- standard input: `--password-stdin`,
- the environment: `KEYSTILE_MASTER_PASSWORD`, `KEYSTILE_OWNER_PASSWORD`,
  or `KEYSTILE_TOKEN` for a run token or an API token.

## Doctor

Under `keystile run`, with a session token in `HTTPS_PROXY`, `keystile
doctor` checks the agent's side. Otherwise it checks the server's side.
`--agent` and `--server` choose a side. It changes nothing, and prints no
token, password or credential. For why it does not fix anything, see
[ADR 016](https://github.com/getkeystile/keystile/blob/main/docs/adr/016-doctor-checks-and-does-not-fix.md).

Each check is `{"id", "status", "message", "fix"?}`, and `status` is one of
`pass`, `warn`, `fail` and `skip`.

| Side | Checks (`id`) |
|---|---|
| agent | `environment` (the variables of `keystile run`), `proxy` (it answers), `session` (`GET /api/v1/session` with `KEYSTILE_ENDPOINT`, trusting `KEYSTILE_ENDPOINT_CA_FILE` when it is set; it lists the hosts that the session reaches, and warns when every host is refused), `proposals` (where the agent can propose a service, or skipped when the vault takes no proposals), `ca` (`SSL_CERT_FILE` is keystile's CA), `tls` (a TLS handshake through the proxy with a service's host; no request is sent) |
| server | `data_dir` (exists, mode 0700; not with PostgreSQL), `database_tls` (PostgreSQL only: warns unless `sslmode=verify-full` for a server that is not local), `database` (opened read-only: the schema version, the data key; a PostgreSQL URL is shown without its password), `master_password` (only when given, as to `keystile server`), `ca` (expiry), `stored_rows` (services, and services of pending proposals, whose path prefix this version refuses or writes otherwise, such as one with a stray `%`, and rows that do not decode; see [Hosts and paths](/keystile/how-it-works/services/#hosts-and-paths)), `listen` and `proxy-listen` (free, or a keystile answers there), `proxy-exposed`, `oidc` and `public_url` (discovery, HTTPS) |

## An HTTPS Web API

The commands that call the Web API (`run`, `run-token` and `doctor`) check
an HTTPS endpoint's certificate with ocaml-tls, against the host name, or
the IP address when the endpoint gives one. See
[ADR 019](https://github.com/getkeystile/keystile/blob/main/docs/adr/019-the-cli-calls-the-web-api-with-ocaml-tls.md).

They trust the first of these that is set:

1. the file in `SSL_CERT_FILE`,
2. the file in `NIX_SSL_CERT_FILE`,
3. the system's store: the System and system root keychains on macOS, or
   the usual bundle under `/etc` on Linux.

They also trust the file in `OCAML_EXTRA_CA_CERTS`. `SSL_CERT_DIR` is not
read, and an empty variable fails.

To find the system's store, `keystile` runs `uname`, and `security` on
macOS. In a minimal container without them, set `SSL_CERT_FILE`.

A certificate that does not verify fails with `unreachable`, and a message
that contains `authentication failure`.

## Error codes and exit codes

| Exit | Codes |
|---|---|
| 0 | Success. |
| 1 | `unreachable` (no answer from the Web API, or an HTTPS endpoint whose host TLS cannot check as a name or an IP address), `io_error`, `skill_modified` (`skills add` found a skill that a person changed, and wrote nothing), `failed` (anything else; the message says what), and the Web API's codes (`bad_request`, `unauthorized`, `forbidden`, `not_found`, `conflict`, `invalid`, `too_many_attempts`, `internal`). |
| 2 | `usage` (the command line), `input_required`, `wrong_token_kind` (`KEYSTILE_TOKEN` holds another kind of token), `passwords_differ` (the two passwords typed at a prompt differ). |
| 3 | `keystile doctor` ran, and a check failed. The output is a success (`ok` is true): the checks are in `data`. |

`keystile run` has exit codes of its own. See [`keystile run`](#keystile-run).

## `keystile run`

`keystile run -- <command>` creates a session with the run token in
`KEYSTILE_TOKEN`, and runs the command with the proxy environment. It
revokes the session when:

- the command exits,
- keystile fails before it starts the command, for example when the CA
  cannot be fetched or written,
- keystile gets `SIGHUP`, `SIGTERM`, `SIGINT` or `SIGQUIT` before it starts
  the command. It then exits with 128 plus the signal number.

Once the command runs, keystile passes `SIGHUP` (the terminal closed) and
`SIGTERM` to it, and waits for it to exit before it revokes the session.
`SIGINT` and `SIGQUIT` from the terminal reach the command directly.

| Exit | When |
|---|---|
| The command's status | The command exited. |
| 128 plus the signal number | A signal ended the command, or reached keystile before the command started. |
| 125 | keystile's own error. |
| 126 | The command cannot run (`cannot_run`). |
| 127 | The command is not found (`command_not_found`). |

For sessions and run tokens, see
[Authentication and permissions](/keystile/how-it-works/authentication/#sessions).

## Changes

Adding a key, a code or a command is not a breaking change. Removing or
renaming a key or a code, changing what one means, or changing an exit code
is: it gets a `!` in the commit title ([CONTRIBUTING.md](https://github.com/getkeystile/keystile/blob/main/CONTRIBUTING.md))
and a line in the release notes.
