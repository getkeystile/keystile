---
title: systemd
description: Running keystile server as a systemd service.
---

The unit below runs `/usr/local/bin/keystile`. With Nix, put keystile there
with an out link, which also keeps the build from being garbage-collected:

```sh
sudo nix build github:getkeystile/keystile --out-link /opt/keystile
sudo ln -s /opt/keystile/bin/keystile /usr/local/bin/keystile
```

To upgrade, run the `nix build` again and restart the service.

```ini
# /etc/systemd/system/keystile.service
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

`/etc/keystile/master-password` is readable by root only; systemd hands a
copy to the service. `RuntimeDirectory` makes `/run/keystile` for the socket,
which only the service and the group `caddy` can connect to; without Caddy on
the machine, leave out `--listen-socket`, `--listen-socket-group` and
`SupplementaryGroups`. With `DynamicUser`, run `keystile init` once as a
transient unit so that the data directory belongs to the service:

```sh
systemd-run --pty -p DynamicUser=yes -p StateDirectory=keystile \
  -E KEYSTILE_DATA_DIR=/var/lib/keystile \
  /usr/local/bin/keystile init --email you@example.com
```

