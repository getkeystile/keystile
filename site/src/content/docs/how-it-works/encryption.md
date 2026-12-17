---
title: Encryption and keys
---

keystile encrypts every secret that it stores with one data key, and keeps
that key encrypted with a key derived from the master password. Tokens and
user passwords are stored only as hashes.

## The data key

The data key is 256 random bits, made by `keystile init`. It encrypts every
secret at rest:

- credential values,
- the refresh tokens and client secrets of OAuth credentials,
- the OAuth credentials that are being connected,
- the CA's key.

`keystile init` also makes the CA and the first owner. If several
`keystile init` run at once on one database, only the first one writes a
data key. The others stop with "already initialized".

## The master password

keystile derives a key encryption key from the master password, with
scrypt and a random 128-bit salt. scrypt is a memory-hard function, so
guessing the password is slow (see
[ADR 010](https://github.com/getkeystile/keystile/blob/main/docs/adr/010-scrypt-and-mirage-crypto.md)).
The key encryption key wraps the data key, and is never stored.

At start, `keystile server` reads the master password, derives the key
encryption key, unwraps the data key, and keeps only the data key in memory.
A wrong password stops the server. For the ways to give the password, see
[Give the server the master password](/keystile/deploy/master-password/).

Changing the master password wraps the data key again, and does not
re-encrypt the credentials. The server reads the master password only when
it starts. There is no command to rotate the data key itself.

The master password has at least 12 characters.

## How values are encrypted

Each value is encrypted with AES-256-GCM and a random 96-bit nonce. The
stored value is `version || nonce || ciphertext || tag`.

The associated data binds a ciphertext to its place, such as
`keystile:credential:<vault id>:<key>`. An OAuth credential's refresh token
and client secret use `keystile:oauth-refresh:...` and
`keystile:oauth-client-secret:...`. So a value copied to another row or
column does not decrypt.

## Tokens

UI sessions, API tokens, run tokens, sessions and agent tokens use tokens of
256 random bits, in base64url, with a prefix: `ks_ui_`, `ks_api_`,
`ks_run_`, `ks_sess_` and `ks_agent_`. The prefix lets secret scanners find them.

keystile stores only the SHA-256 hash of a token, and shows the token once.

## User passwords

User passwords are hashed with scrypt, as the master password is, with a
salt for each user. The parameters are stored next to the hash, so they can
be raised later. Hashes are compared in constant time.

A user's password has at least 12 characters.

## Where the data is

With SQLite, the database is `keystile.db` in the data directory. It is
given by `--data-dir` or `KEYSTILE_DATA_DIR`, by default
`$XDG_DATA_HOME/keystile` or `~/.local/share/keystile`, and created with
mode 0700. With PostgreSQL, the database is given as a URL, and there is no
data directory. See
[PostgreSQL](/keystile/deploy/postgresql/).

## Memory

Secrets in memory are OCaml strings, and the garbage collector can copy
them. So keystile does not promise to wipe secrets from memory.
