---
title: First start
---

```sh
keystile init --email you@example.com --data-dir /var/lib/keystile
```

`init` asks for the master password and the first owner's password (at least
12 characters each), or reads them from `--master-password-file` and
`--owner-password-file`, or from `KEYSTILE_MASTER_PASSWORD` and
`KEYSTILE_OWNER_PASSWORD`. Keep the master password somewhere safe and apart
from the backups: without it, the credentials cannot be decrypted.

`keystile doctor` checks the setup before the server starts, with the same
options as `keystile server`: the data directory and its mode, the database,
the CA, the addresses and the OpenID Connect provider, and the master
password when it is given. It changes nothing; see [Command line](/keystile/reference/cli/#doctor).
