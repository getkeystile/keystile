---
title: Encryption and keys
---

- **Data key (DEK)**: 256 random bits, created by `keystile init`. Every
  secret at rest is encrypted with it: credential values, the refresh
  tokens and client secrets of OAuth credentials, the OAuth credentials
  being connected, and the CA key.
  `init` writes the wrapped key only if there is none, in one statement, and
  then creates the CA and the owner: of inits run at once on one database,
  one does, and the others stop as already initialized.
- **Key encryption key (KEK)**: derived from the master password with a
  memory-hard function, scrypt (see [ADR 010](https://github.com/getkeystile/keystile/blob/main/docs/adr/010-scrypt-and-mirage-crypto.md)), and a random
  128-bit salt. It wraps the DEK. It is never stored.
- **Cipher**: AES-256-GCM with a random 96-bit nonce for each encryption.
  The stored value is `version || nonce || ciphertext || tag`. The
  associated data binds a ciphertext to its place, such as
  `keystile:credential:<vault id>:<key>` (`keystile:oauth-refresh:...` and
  `keystile:oauth-client-secret:...` for an OAuth credential's refresh token
  and client secret), so that a value copied to another row or column does
  not decrypt.
- **Data directory**: the database lives in `keystile.db` in a directory
  given by `--data-dir` or `KEYSTILE_DATA_DIR`, by default
  `$XDG_DATA_HOME/keystile` or `~/.local/share/keystile`, created with mode
  0700. With PostgreSQL, the database is in a URL instead
  ([Storage](https://github.com/getkeystile/keystile/blob/main/docs/architecture.md#storage)), and there is no data directory. The master password and the passwords of users have at least 12
  characters.
- **Start**: `keystile server` reads the master password from
  `KEYSTILE_MASTER_PASSWORD` (then removes it from the environment), from a
  file given by `--master-password-file`, from stdin with `--password-stdin`,
  or from a prompt. It derives the KEK, unwraps the DEK and keeps only the
  DEK in memory. A wrong password stops the server.
- **Change**: changing the master password wraps the DEK again. Credentials
  are not re-encrypted. The server reads the master password only when it
  starts (see [Giving the server the master password](/keystile/deploy/master-password/)).
  There is no command to rotate the DEK itself.
- **Tokens** (UI sessions, API tokens, run tokens, proxy sessions): 256
  random bits, encoded in base64url with a prefix (`ks_ui_`, `ks_api_`,
  `ks_run_`, `ks_sess_`) so
  that secret scanners can find them. Only their SHA-256 hash is stored. The
  raw token is shown once.
- **User passwords**: hashed with the same function as the KEK, with a salt
  per user and the parameters stored next to the hash so that they can be
  raised later. Compared in constant time.
- **Memory**: secrets are OCaml strings; the garbage collector can copy them,
  so keystile does not promise to wipe them from memory.
