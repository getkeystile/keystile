---
title: Getting keystile
description: The install script, Homebrew, mise, single binaries, Nix and the container image.
---

- With the install script:

  ```sh
  curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sh
  ```

  It downloads the binary for this machine, checks it against the release's
  `checksums.txt`, and, if `gh` is installed and logged in, with
  `gh attestation verify`. It puts `keystile` in `KEYSTILE_INSTALL_DIR`, or
  in `/usr/local/bin` if it can write there, otherwise in `~/.local/bin`, and
  never runs `sudo`. `KEYSTILE_VERSION` chooses a version (by default, the
  latest).
- With Homebrew, on macOS (Apple silicon) or Linux:
  `brew install getkeystile/tap/keystile`. The formula installs the same
  binaries.
- With mise: `mise use github:getkeystile/keystile`, which takes the same
  archive for this machine from the GitHub releases.
- As a single binary: download
  `keystile_<version>_<os>_<arch>.tar.gz` for `darwin_arm64` (macOS 14 or
  later on Apple silicon), `linux_amd64` or `linux_arm64` from the
  [GitHub releases](https://github.com/getkeystile/keystile/releases), check
  it against `checksums.txt` and with
  `gh attestation verify <file> --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml`,
  and put
  `keystile` on the `PATH`. It needs nothing else: the libraries are linked
  in (on Linux, statically with musl). Each archive also holds `LICENSE`,
  `THIRD_PARTY_LICENSES` (the licenses of those libraries) and `README.md`.
- With Nix, built from source:
  `nix run github:getkeystile/keystile/v<version> -- --help`, or
  `nix profile install github:getkeystile/keystile/v<version>` (without
  `/v<version>`, it builds main).
- As a container image: `ghcr.io/getkeystile/keystile:<version>`, or the
  same image on Docker Hub as `getkeystile/keystile:<version>`, for
  amd64 and arm64. The image holds only the Linux binary above, the CA
  certificates, and `LICENSE`,
  `THIRD_PARTY_LICENSES` and `CA_CERTIFICATES` (their license) in
  `/usr/share/doc/keystile`: no shell. It runs as
  user 65532, keeps its data in the `/data` volume and starts
  `keystile server` on `0.0.0.0:14321` and `0.0.0.0:14322`. Its provenance can be checked with
  `gh attestation verify oci://ghcr.io/getkeystile/keystile:<version> --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml`
  (or `oci://docker.io/getkeystile/keystile:<version>`).

