---
title: Run keystile in a container
sidebar:
  label: Containers
---

This page runs keystile from its container image,
`ghcr.io/getkeystile/keystile:<version>`, with Docker. The image runs as
user 65532 and keeps its data in the `/data` volume.

## Before you begin

- Docker, or Podman (see [With Podman](#with-podman)).
- The master password file, as in
  [Create the master password file](/keystile/deploy/first-start/#create-the-master-password-file).

## Run the server

1. Copy the master password file for user 65532. A bind mount keeps the
   file's owner and mode from the host, so the container cannot read a file
   that only root can read.

   ```sh
   sudo install -o 65532 -g 65532 -m 0400 /etc/keystile/master-password \
     /etc/keystile/master-password.container
   ```

2. Create the volume and run `init`, as in
   [Initialize keystile](/keystile/deploy/first-start/#in-a-container).
3. Create a network for keystile and the agent containers:

   ```sh
   docker network create keystile
   ```

4. Start the server:

   ```sh
   docker run -d --name keystile --restart unless-stopped \
     --network keystile \
     -v keystile-data:/data \
     -v /etc/keystile/master-password.container:/run/secrets/master-password:ro \
     -p 127.0.0.1:14321:14321 \
     ghcr.io/getkeystile/keystile:<version> \
     server --listen 0.0.0.0:14321 --proxy-listen 0.0.0.0:14322 \
     --proxy-public-address keystile:14322 \
     --master-password-file /run/secrets/master-password
   ```

5. Check its log:

   ```sh
   docker logs keystile
   ```

   ```
   keystile: [INFO] proxy listening on 0.0.0.0:14322
   keystile: [INFO] API listening on 0.0.0.0:14321
   ```

The server exits with an error when a listener cannot listen or stops, and
`--restart unless-stopped` starts it again. `docker stop` sends `SIGTERM`,
and the server exits with status 0.

The Web listener is published on loopback only, and the proxy is not
published. Before you publish them elsewhere, see
[Put keystile on the network](/keystile/deploy/network/).

## Reach keystile from agent containers

Start agent containers with `--network keystile`. They reach the proxy at
`keystile:14322`, and the Web API at `http://keystile:14321`:

```sh
keystile run --endpoint http://keystile:14321 -- <command>
```

`keystile run` puts `keystile` in `NO_PROXY`, so the agent reaches the Web
API directly.

`--proxy-public-address keystile:14322` makes every proxy URL name
`keystile:14322`. Agents on the host cannot resolve that name. If agents run
only on the host, leave out `--network` and `--proxy-public-address`, and add
`-p 127.0.0.1:14322:14322`.

## Set the public URL

Set `--public-url` to the address that browsers use, such as
`https://keystile.example.com`. OpenID Connect and connecting OAuth
credentials send browsers back to it. Do not set it to
`http://keystile:14321`, because the browser on the host cannot reach that
name.

Agents under `keystile run` do not need to reach `--public-url`. See
[Proposals](/keystile/how-it-works/proposals/).

## With Podman

A Podman secret replaces the copy of step 1:

1. Create the secret:

   ```sh
   podman secret create keystile-master-password /etc/keystile/master-password
   ```

2. In step 4, replace
   `-v /etc/keystile/master-password.container:/run/secrets/master-password:ro`
   with:

   ```sh
   --secret keystile-master-password,target=master-password,uid=65532,mode=0400
   ```
