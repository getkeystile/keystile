---
title: Deploy keystile
sidebar:
  label: Overview
---

These pages show how to run keystile as a service that several people and
agents use. To try keystile on your own machine first, see
[Getting started](/keystile/start/getting-started/).

## What you deploy

keystile is one process, `keystile server`. It has two listeners:

- The Web listener serves the Web UI and the Web API. It listens on
  `127.0.0.1:14321` by default (`--listen`).
- The proxy is what agents send their requests to. It listens on
  `127.0.0.1:14322` by default (`--proxy-listen`).

keystile keeps its data in one SQLite database in the data directory
(`--data-dir`), or in PostgreSQL. The credentials in it are encrypted with
the master password. keystile does not store the master password, so the
server needs it each time it starts.

## Steps

Follow these in order. Skip the ones that do not apply to you.

1. [Install keystile](/keystile/start/install/) on the server.
2. Choose how to run it: [with systemd](/keystile/deploy/systemd/) or
   [in a container](/keystile/deploy/containers/). Read that page before
   you run anything.
3. To keep the data in PostgreSQL instead of SQLite, read
   [PostgreSQL](/keystile/deploy/postgresql/).
4. [Initialize keystile](/keystile/deploy/first-start/): create the master
   password file and run `keystile init` once.
5. Start the server as the page from step 2 shows.
   [Give the server the master password](/keystile/deploy/master-password/)
   explains the ways it can read it.
6. [Run agents as another OS user](/keystile/deploy/keep-agents-apart/)
   than the server.
7. [Put keystile on the network](/keystile/deploy/network/): the Web UI
   behind a reverse proxy, the proxy on a trusted network.
8. [Set up backups](/keystile/deploy/backups-and-upgrades/#backups).

Later, as you need them:

- [Log in with an OpenID Connect provider](/keystile/deploy/openid-connect/).
- [Connect OAuth credentials](/keystile/deploy/oauth-credentials/).
- [Run several servers](/keystile/deploy/several-servers/) on one
  PostgreSQL database.
- [Upgrade keystile](/keystile/deploy/backups-and-upgrades/#upgrades).
