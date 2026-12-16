---
title: Run keystile with systemd
sidebar:
  label: systemd
---

This page runs `keystile server` as a systemd service, under a user of its
own that systemd creates.

## Before you begin

- A Linux machine with systemd, and root on it.
- The master password file, as in
  [Create the master password file](/keystile/deploy/first-start/#create-the-master-password-file).

## Install the binary

The unit below runs `/usr/local/bin/keystile`. The
[install script](/keystile/start/install/) puts keystile there when it runs
as root:

```sh
curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sudo sh
```

With Nix, build keystile to an out link and link the binary there. The out
link also keeps the build from being garbage-collected.

```sh
sudo nix build github:getkeystile/keystile --out-link /opt/keystile
sudo ln -s /opt/keystile/bin/keystile /usr/local/bin/keystile
```

## Write the unit

Save this as `/etc/systemd/system/keystile.service`:

```ini
[Unit]
Description=keystile
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/keystile server --secure-cookies \
  --listen-socket /run/keystile/web.sock --listen-socket-group caddy \
  --master-password-file ${CREDENTIALS_DIRECTORY}/master-password
Environment=KEYSTILE_DATA_DIR=/var/lib/keystile
LoadCredential=master-password:/etc/keystile/master-password
DynamicUser=yes
StateDirectory=keystile
StateDirectoryMode=0700
RuntimeDirectory=keystile
SupplementaryGroups=caddy
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

What the unit does:

- `LoadCredential` hands the service a copy of the master password file.
  The file itself stays readable by root only.
- `RuntimeDirectory` creates `/run/keystile` for the Web listener's socket.
  Only the service and the group `caddy` can connect to it. See
  [Put keystile on the network](/keystile/deploy/network/).
- `Restart=on-failure` starts the server again if it exits with an error.
  The server exits with an error when a listener cannot listen or stops.
  `systemctl stop` sends `SIGTERM`, and the server exits with status 0.

Without Caddy on the machine, leave out `--listen-socket`,
`--listen-socket-group` and `SupplementaryGroups`.

## Initialize and start

1. Run `keystile init` as a transient unit, as in
   [Initialize keystile](/keystile/deploy/first-start/#with-systemd).
2. Start the service, and start it at boot too:

   ```sh
   sudo systemctl daemon-reload
   sudo systemctl enable --now keystile
   ```

3. Check its log:

   ```sh
   journalctl -u keystile
   ```

   The server logs the addresses it listens on:

   ```
   keystile: [INFO] proxy listening on 127.0.0.1:14322
   keystile: [INFO] API listening on /run/keystile/web.sock
   keystile: [INFO] API listening on 127.0.0.1:14321
   ```

   `wrong master password` means that the file and `init` had different
   master passwords.

To upgrade, see [Upgrades](/keystile/deploy/backups-and-upgrades/#upgrades).
