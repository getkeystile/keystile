---
title: Install keystile
sidebar:
  label: Install
---

keystile is a single binary for macOS 14 or later on Apple silicon, and for
Linux on amd64 and arm64. On an Intel Mac or on Windows, run the
[container image](#container-image) instead.

Every way below gives you the same `keystile` command. The install script
is the quickest.

## Install script

```sh
curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sh
```

The script downloads the binary for your machine and checks it against the
release's `checksums.txt`. If `gh` is installed and logged in, it also checks
the binary with `gh attestation verify`. It never runs `sudo`.

It puts `keystile` in `/usr/local/bin` if it can write there, and otherwise
in `~/.local/bin`. Two environment variables change that:

- `KEYSTILE_INSTALL_DIR` sets the directory.
- `KEYSTILE_VERSION` sets the version. By default, the script installs the
  latest release.

For example, to install version 0.2.0:

```sh
curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh |
  KEYSTILE_VERSION=0.2.0 sh
```

## Homebrew

On macOS or Linux:

```sh
brew install getkeystile/tap/keystile
```

## mise

```sh
mise use -g github:getkeystile/keystile
```

mise downloads the same archive from the GitHub releases. To choose a
version, add `@<version>`, such as `github:getkeystile/keystile@0.2.0`.

## aqua

```sh
aqua g -i getkeystile/keystile
aqua i
```

`aqua g -i` adds keystile to your `aqua.yaml` with the latest version, such
as `getkeystile/keystile@v0.2.0`, and `aqua i` installs it. aqua downloads
the same archive from the GitHub releases, and checks it against
`checksums.txt` and its attestation.

keystile is in the aqua registry from
[v4.606.0](https://github.com/aquaproj/aqua-registry/releases/tag/v4.606.0).
If the `ref` of the standard registry in your `aqua.yaml` is older, update
it with `aqua update -r`.

## Single binary

1. Download `keystile_<version>_<os>_<arch>.tar.gz` from the
   [GitHub releases](https://github.com/getkeystile/keystile/releases).
   `<os>_<arch>` is `darwin_arm64`, `linux_amd64` or `linux_arm64`.
2. Download `checksums.txt` from the same release, and check the archive:

   ```sh
   shasum -a 256 --check --ignore-missing checksums.txt
   ```

3. Optionally, check where the archive was built:

   ```sh
   gh attestation verify keystile_<version>_<os>_<arch>.tar.gz \
     --repo getkeystile/keystile \
     --signer-workflow getkeystile/keystile/.github/workflows/release.yml
   ```

   The release also has the attestation as
   `keystile_<version>_<os>_<arch>.intoto.jsonl`. To check the archive with
   that file instead of fetching the attestation from GitHub, add
   `--bundle keystile_<version>_<os>_<arch>.intoto.jsonl`.

4. Extract the archive, and put `keystile` in a directory on your `PATH`.

The binary needs no other files. Its libraries are linked in, statically
with musl on Linux. The archive also holds `README.md`, `LICENSE`, and
`THIRD_PARTY_LICENSES` with the licenses of those libraries.

## Nix

Nix builds keystile from source. Run a version without installing it:

```sh
nix run github:getkeystile/keystile/v<version> -- --help
```

Or install it in your profile:

```sh
nix profile install github:getkeystile/keystile/v<version>
```

Without `/v<version>`, Nix builds the `main` branch.

## Container image

The image `ghcr.io/getkeystile/keystile:<version>` is for Linux on amd64 and
arm64. It holds only the Linux binary, the CA certificates and their
licenses, with no shell. It starts `keystile server`.

To check where the image was built:

```sh
gh attestation verify oci://ghcr.io/getkeystile/keystile:<version> \
  --repo getkeystile/keystile \
  --signer-workflow getkeystile/keystile/.github/workflows/release.yml
```

To run it, see [Run keystile in a container](/keystile/deploy/containers/).

## Check the installation

```sh
keystile --version
```

It prints the version, such as `0.2.0`. Next, follow
[Getting started](/keystile/start/getting-started/).
