---
title: Containers
---

The image runs as user 65532, and a bind mount keeps the file's owner and
mode from the host, so the container cannot read a password file that only
root can. Give it a copy that user 65532 owns:

```sh
sudo install -o 65532 -g 65532 -m 0400 /etc/keystile/master-password \
  /etc/keystile/master-password.container
docker volume create keystile-data
docker network create keystile
docker run --rm -it -v keystile-data:/data \
  ghcr.io/getkeystile/keystile:<version> init --email you@example.com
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

Agent containers started with `--network keystile` reach the proxy at
`keystile:14322`, the address that `--proxy-public-address` puts in proxy
URLs, and the Web API at `http://keystile:14321`, directly: `keystile run
--endpoint http://keystile:14321` puts `keystile` in `NO_PROXY`. Every proxy URL then names
`keystile:14322`, so agents on the host cannot use them. If agents run only on
the host, leave out `--network` and `--proxy-public-address`, and add
`-p 127.0.0.1:14322:14322`.

The `proposals_url` that a refused agent gets comes from `--public-url`, else
from the address the Web API listens on, with `0.0.0.0` turned into
`127.0.0.1` ([Proposals](/keystile/how-it-works/proposals/)). With the example above,
it is `http://127.0.0.1:14321`, which an agent container cannot reach. The
`keystile-agent` skill and `keystile doctor` propose at
`$KEYSTILE_ENDPOINT/api/v1/session/proposals` and read `proposals_url` only
as a sign that the vault takes proposals, so `--public-url` only has to be an
address that browsers reach. Do not set `--public-url` to
`http://keystile:14321`: OpenID Connect and connecting OAuth credentials send
browsers back to it, and the browser on the host cannot reach that name.

With Podman, a secret does the same without the copy:
`podman secret create keystile-master-password /etc/keystile/master-password`,
then `--secret keystile-master-password,target=master-password,uid=65532,mode=0400`
in place of the second `-v`.

The Web API is published on loopback only, and the proxy not at all; see
[Network](/keystile/deploy/network/) before publishing them elsewhere.
