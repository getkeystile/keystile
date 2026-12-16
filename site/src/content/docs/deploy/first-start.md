---
title: Initialize keystile
sidebar:
  label: First start
---

`keystile init` creates the database, the data key, the CA and the first
owner. Run it once, before the server starts for the first time. This page
has the `init` command for each way of running keystile.

## Before you begin

- [Install keystile](/keystile/start/install/), or have the container image.
- Choose how the server runs: [with systemd](/keystile/deploy/systemd/),
  [in a container](/keystile/deploy/containers/), or by hand.
- For PostgreSQL, create the database URL file as in
  [PostgreSQL](/keystile/deploy/postgresql/).

## Choose the master password

The master password encrypts the data key, which encrypts the credentials.
keystile does not store it. Both the master password and the first owner's
password need at least 12 characters.

:::caution
Keep the master password somewhere safe, apart from the backups. Without it,
nobody can decrypt the credentials, and a backup cannot be restored.
:::

## Create the master password file

If you start the server by hand, skip this section. The server asks for the
master password when it starts.

The server reads the master password from a file when it starts. The file
holds the password on one line, readable only by root. The
[systemd unit](/keystile/deploy/systemd/) and the
[container](/keystile/deploy/containers/) start from
`/etc/keystile/master-password`.

1. Read the master password into a shell variable. Nothing is shown while
   you type or paste it.

   ```sh
   read -rs MASTER_PASSWORD
   ```

2. Write it to the file. `umask 077` makes the directory and the file
   readable by root only.

   ```sh
   printf '%s\n' "$MASTER_PASSWORD" |
     sudo sh -c 'umask 077 && mkdir -p /etc/keystile && cat > /etc/keystile/master-password'
   unset MASTER_PASSWORD
   ```

3. Check the file's mode:

   ```sh
   sudo ls -l /etc/keystile/master-password
   ```

   ```
   -rw------- 1 root root 22 Dec 16 22:40 /etc/keystile/master-password
   ```

## Run init

`init` asks for the master password and the owner's password twice each.
If you created the master password file, type the same master password as
in the file. Run only the command for your setup.

### With systemd

Run `init` as a transient unit with `DynamicUser`, so that the data directory
belongs to the service:

```sh
sudo systemd-run --pty -p DynamicUser=yes -p StateDirectory=keystile \
  -E KEYSTILE_DATA_DIR=/var/lib/keystile \
  /usr/local/bin/keystile init --email you@example.com
```

### In a container

Create the volume, and run `init` in a throwaway container that uses it:

```sh
docker volume create keystile-data
docker run --rm -it -v keystile-data:/data \
  ghcr.io/getkeystile/keystile:<version> init --email you@example.com
```

### With PostgreSQL

Give `init` the database URL file instead of a data directory:

```sh
sudo keystile init --email you@example.com \
  --database-url-file /etc/keystile/database-url
```

### By hand

Run `init` as the user that will run the server. The data goes to
`~/.local/share/keystile`.

```sh
keystile init --email you@example.com
```

For every setup, the end of the output names where the data went. By hand,
it looks like this:

```
Master password:
Repeat the master password:
Owner password:
Repeat the owner password:
Initialized keystile in /home/you/.local/share/keystile.
```

`init` also reads the passwords from `--master-password-file` and
`--owner-password-file`, or from `KEYSTILE_MASTER_PASSWORD` and
`KEYSTILE_OWNER_PASSWORD`. A script can use those instead of the prompts.

## Check the setup

`keystile doctor` checks the setup without starting the server or changing
anything. Run it as the server's user, with the same options as
`keystile server`. By hand, that is `keystile doctor`. Without
`--master-password-file`, it skips the `master_password` check.

```sh
keystile doctor
```

```
ok    data_dir         /home/you/.local/share/keystile is private to its owner
ok    database         schema version 13
skip  master_password  not given; give it with --master-password-file, --password-stdin or KEYSTILE_MASTER_PASSWORD to check it
ok    ca               the CA is valid for 3650 more days
ok    listen           the Web API can listen on 127.0.0.1:14321
ok    proxy-listen     the proxy can listen on 127.0.0.1:14322
skip  oidc             no --oidc-issuer
```

A `FAIL` line has a `fix:` line below it. See
[Command line](/keystile/reference/cli/#doctor).

Next, start the server as the page for your setup shows.
