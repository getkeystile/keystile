---
title: Deploying keystile
description: keystile server, its two listeners, and where it keeps its data.
sidebar:
  label: Overview
---

keystile is one process, `keystile server`, with two listeners:

- the Web UI and the Web API, on `127.0.0.1:14321` by default (`--listen`);
- the proxy that agents use, on `127.0.0.1:14322` by default
  (`--proxy-listen`, or `--no-proxy` to turn it off).

Proxy URLs that keystile hands out (`proxy_url`, `keystile run`) name the
address the proxy listens on, with loopback for `0.0.0.0` and `::`. Where
agents reach it by another name, give that with `--proxy-public-address`
(`KEYSTILE_PROXY_PUBLIC_ADDRESS`), such as `keystile:14322` or
`[fd00::1]:14322`.

If either cannot listen, or stops, the server exits with a non-zero status,
so that systemd's `Restart=` or the container runtime notices. `SIGTERM` or
`SIGINT` stops it with status 0, also as PID 1 in a container.

Everything is in one SQLite database, `keystile.db`, in the data directory
(`--data-dir` or `KEYSTILE_DATA_DIR`), or in a PostgreSQL database
([PostgreSQL](/keystile/deploy/postgresql/)). Credentials in it are encrypted with a
data key, which is wrapped with the master password. The master password is
not stored anywhere: the server needs it each time it starts.
