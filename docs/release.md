# Releasing

Nothing is published until an owner pushes a tag. The workflows build and
check on pull requests. The steps below are done by hand.

Each release of keystile and of the Terraform provider follows the first two
sections. The setup that was done once, for v0.1.0, is at the end.

## Each release of keystile

The version is in `lib/keystile.ml`. `keystile --version`, the Nix package and
the container image take it from there. Set the new version in your shell
first; the commands below use it:

```sh
VERSION=0.2.2
```

1. Check the service templates
   ([ADR 031](adr/031-a-small-built-in-service-catalog.md)): open every
   `docs_url` of `catalog/services.json`, and compare the header, what comes
   before the value (such as `Bearer`), the host and the path with the
   template. Some pages show the header only in one tab, such as "REST". Fix
   a difference in a pull request of its own first, because the binaries hold
   the catalog.
2. Open a pull request that sets the version in `lib/keystile.ml` and where
   it is written out: `skills/keystile-setup/SKILL.md`, `test/cli/skills.t`,
   and the examples of the install page, `scripts/homebrew-formula.sh` and
   this page. Say in the pull request on what date the templates were
   checked, then merge it.
3. Wait for the CI run of the merge on main to pass. Its `release` jobs fill
   [the Cachix cache](#the-cachix-cache).
4. Tag the merge commit on main and push the tag:

   ```sh
   git switch main && git pull --ff-only
   git tag -s "v$VERSION" -m "v$VERSION"
   git push origin "v$VERSION"
   ```

5. Wait for the Release run of the tag to pass. It makes a **draft** GitHub
   release with the archives, `install.sh` and `checksums.txt`, and pushes
   the image. [What the Release workflow does](#what-the-release-workflow-does)
   has the details.

   If the run fails, run the failed jobs again. If the code has to change,
   do not move or delete the tag: a ruleset forbids it. Merge the fix and
   release the next patch version. If a job could not connect somewhere, see
   [When Harden-Runner blocks a release](#when-harden-runner-blocks-a-release).
6. Write the release notes in `notes.md`. Check the files of the draft
   release on GitHub, then publish it with the notes:

   ```sh
   gh release edit "v$VERSION" --notes-file notes.md --draft=false
   ```

   Publishing makes the release immutable: its files and its tag cannot
   change afterwards. Publishing also runs `.github/workflows/homebrew.yml`,
   which updates the Homebrew formula. See [The Homebrew tap](#the-homebrew-tap).
7. Check the image and a binary:

   ```sh
   gh attestation verify "oci://ghcr.io/getkeystile/keystile:$VERSION" --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
   docker run --rm "ghcr.io/getkeystile/keystile:$VERSION" --version
   gh release download "v$VERSION" --repo getkeystile/keystile --pattern "keystile_${VERSION}_darwin_arm64.tar.gz" --pattern checksums.txt
   shasum -a 256 --check --ignore-missing checksums.txt
   gh attestation verify "keystile_${VERSION}_darwin_arm64.tar.gz" --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
   gh release download "v$VERSION" --repo getkeystile/keystile --pattern "keystile_${VERSION}_darwin_arm64.intoto.jsonl"
   gh attestation verify "keystile_${VERSION}_darwin_arm64.tar.gz" --bundle "keystile_${VERSION}_darwin_arm64.intoto.jsonl" --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
   ```

   `docker run` prints the version. `shasum` prints `OK` for the archive.
   The second `gh attestation verify` checks the bundle attached to the
   release, without fetching the attestation from GitHub.

8. Check the Homebrew formula, on a Mac:

   ```sh
   brew update && brew install getkeystile/tap/keystile && brew test keystile
   brew audit --strict --online getkeystile/tap/keystile
   ```

9. After a release of the provider, read the Harden-Runner insights of its
   job, linked from the job's summary, and decide whether it moves to `block`
   ([ADR 049](adr/049-monitor-the-runners-network-with-harden-runner.md)).

## Each release of the Terraform provider

The registries take the provider from its own repository,
`getkeystile/terraform-provider-keystile`. See
[The Terraform provider's repository](#the-terraform-providers-repository) for
why. Set the provider's new version first:

```sh
VERSION=0.2.0
```

1. Merge the provider's changes here. `.go-version` is the Go that builds the
   release: raise it to the latest patch on [go.dev](https://go.dev/dl/)
   first, at least 7 days old unless it fixes a vulnerability that matters.
2. Push the directory's history to the provider repository:

   ```sh
   git subtree split --prefix terraform-provider-keystile -b provider-release
   git push git@github.com:getkeystile/terraform-provider-keystile.git provider-release:main
   ```

3. In the provider repository, tag `main` and push the tag:

   ```sh
   git tag -s "v$VERSION" -m "v$VERSION" && git push origin "v$VERSION"
   ```

4. Wait for its release workflow to pass. It builds the provider for Linux,
   macOS, Windows and FreeBSD with GoReleaser, signs the checksums, and makes
   a **draft** GitHub release.
5. Check the files, and publish the release. The registries pick up
   published releases.

## What the Release workflow does

`.github/workflows/release.yml` checks that the tag is the version. Then it
does the following. `0.2.2` stands for the version.
Harden-Runner lets the Linux jobs connect only to the destinations they list,
and records those of the macOS job
([ADR 049](adr/049-monitor-the-runners-network-with-harden-runner.md)).

- It builds the static binaries (`nix build .#archive`) on macOS arm64 and
  Linux amd64 and arm64. It tries each without Nix (`--version`, `init`,
  `doctor`).
- It builds the container image of the Linux binary with Nix on amd64 and
  arm64, and tries it (`init`, then the server answers). It pushes it as
  `ghcr.io/getkeystile/keystile:0.2.2-amd64` or `-arm64`.
- Once all of them have passed, it joins the two images as
  `ghcr.io/getkeystile/keystile:0.2.2`, and attests the image's provenance.
- It writes `checksums.txt` and attests the provenance of the archives,
  `install.sh` and `checksums.txt` in one attestation. It copies the
  attestation's Sigstore bundle once for each archive, as
  `keystile_0.2.2_<os>_<arch>.intoto.jsonl`
  ([ADR 039](adr/039-attach-the-attestation-bundle-to-the-release.md)).
- It makes a **draft** GitHub release with all of these files at once:
  `keystile_0.2.2_darwin_arm64.tar.gz`, `keystile_0.2.2_linux_amd64.tar.gz`,
  `keystile_0.2.2_linux_arm64.tar.gz`, their `.intoto.jsonl` bundles,
  `install.sh` and `checksums.txt`. `install.sh` is the install script from
  the tagged commit. Publishing makes the release immutable, so no file is
  added after the draft.

Each archive holds `keystile`, `LICENSE`, `THIRD_PARTY_LICENSES` and
`README.md`. `THIRD_PARTY_LICENSES` has the licenses of the libraries linked
in, from `nix build .#licenses`. The image holds the two licenses and
`CA_CERTIFICATES`, the MPL-2.0 of the CA certificates, in
`/usr/share/doc/keystile`.

The Linux builds come from [the Cachix cache](#the-cachix-cache). Without it
they take 25 to 40 minutes.

The binaries are built with Nix, with OpenSSL, GMP, SQLite, libpq (without
Kerberos) and libev linked statically, and on Linux with musl. See
[ADR 020](adr/020-release-static-binaries-built-with-nix.md). The image
holds the Linux binary, the CA certificates and the licenses, nothing else
([ADR 032](adr/032-build-the-image-from-the-static-binary.md)). It is
published on ghcr.io only
([ADR 034](adr/034-publish-the-image-on-ghcr-only.md)). There is no
macOS binary for Intel, because nixpkgs no longer builds for
`x86_64-darwin`. A fix to OpenSSL in nixpkgs reaches the binaries only with
a new release.

## When Harden-Runner blocks a release

A job that connects somewhere outside its `allowed-endpoints` gets an
annotation on the run, "DNS resolution for domain ... was blocked", and the
insights linked from its summary show the step and the program. Find out what
needs the destination first. If nothing explains it, an action or a package
may be compromised: do not allow it, and do not release.

Running the jobs again does not take a fixed list: a re-run uses the workflow
of the tag. Add the destination to the job's list on main, then:

- **The Release run failed**, before the release was published: release the
  next patch version. Leave the tag, and delete the draft release if there is
  one. If the image's `X.Y.Z` tag is already on ghcr.io, it may have no
  attestation: delete that version of the package.
- **The Homebrew run failed**, after the release was published: the release is
  complete, and only the formula is old. The workflow cannot be started by
  hand, so push the formula yourself, from a checkout of this repository next
  to an up-to-date one of `getkeystile/homebrew-tap`. Do nothing if a newer
  version is already released: the formula must not go back.

  ```sh
  gh release download "v$VERSION" --repo getkeystile/keystile --pattern checksums.txt --dir release &&
    sh scripts/homebrew-formula.sh "$VERSION" release/checksums.txt > keystile.rb &&
    mv keystile.rb ../homebrew-tap/Formula/keystile.rb &&
    git -C ../homebrew-tap commit -m "keystile $VERSION" Formula/keystile.rb &&
    git -C ../homebrew-tap push origin HEAD
  ```

## The Homebrew tap

`.github/workflows/homebrew.yml` writes the formula from the release's
`checksums.txt` (`scripts/homebrew-formula.sh`). It pushes the formula to
`getkeystile/homebrew-tap` with the `HOMEBREW_TAP_TOKEN` secret. It leaves the
tap alone when a newer version is already published.

`HOMEBREW_TAP_TOKEN` has an expiry. When it expires, the Homebrew workflow
fails and the formula stays at the previous version. Renew the token, and
run the workflow again.

## The Cachix cache

Little of the static Linux build is in cache.nixos.org. musl, OCaml and the
libraries are built from source, which takes 25 to 40 minutes per job.
The Release workflow reads them from the public Cachix cache
[`getkeystile`](https://getkeystile.cachix.org), on the free plan for open
source.

- Runs on main and on tags write to it. The push to main that changes the
  build (`flake.nix`, `flake.lock`, `lib/keystile.ml` or `release.yml`)
  fills it, so the tag's run finds everything but keystile itself.
- Pull requests only read it. One that changes the build builds what the
  cache does not have. A pull request from a branch of this repository could
  still write with the token by changing the workflow. So before giving
  anyone else write access, move the token to the secret of an Environment
  limited to main and `v*` tags.
- keystile's own paths are not written, because they change with every
  commit. `pushFilter` leaves out those with `keystile` in the name. It also
  leaves out the image's `layers.json` and `excludePaths`, the only other
  paths whose closures hold keystile. Cachix pushes whole closures.
- The token is the repository secret `CACHIX_AUTH_TOKEN`, a token of the
  cache that can write. Pull requests from forks get no secrets.
- The cache holds 5 GB. Past that, Cachix removes the paths used least
  recently, and the next run on main writes them again. One nixpkgs
  revision takes about 0.7 GB for both architectures.
- See [ADR 036](adr/036-cache-the-linux-release-build-on-cachix.md).

## opam

`keystile.opam` is generated from `dune-project`. Publishing to
opam-repository (`opam publish`) is left for later.

## One-time setup (done for v0.1.0)

This is the record of what was set up around the first release. Do it
again only for a new repository. [aqua and mise](#aqua-and-mise) has one
step left.

### The public repository

keystile is published from `getkeystile/keystile`. It had to be public before
the first tag, for two reasons:

- On GitHub Free, Pro and Team, artifact attestations work only in public
  repositories. A private one needs GitHub Enterprise Cloud. See
  [Using artifact attestations](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations).
- `release.yml` pushes the image before it attests it.

Before the first tag:

1. Under Settings, "Advanced Security", enable:
   - secret scanning, with push protection;
   - private vulnerability reporting, which [SECURITY.md](../SECURITY.md)
     points to;
   - Dependabot alerts (`.github/dependabot.yml` only sets up the version
     updates).
2. Under Settings, "General", "Releases", enable release immutability. A
   published release's files and tag cannot change.
3. Under Settings, "Rules", add two rulesets:
   - for main: pull requests required, signed commits, and no deletion or
     force push;
   - for tags `v*`: no deletion or update.

   These and release immutability were added after v0.1.0.
4. Add the secrets `HOMEBREW_TAP_TOKEN` (see [the tap](#the-tap)) and
   `CACHIX_AUTH_TOKEN` (see [the Cachix cache](#the-cachix-cache)).
5. Under Settings, "General", enable Discussions, and keep only a Q&A
   category in it. `.github/ISSUE_TEMPLATE/config.yml` sends questions
   there.
6. Under Settings, "Pages", set the source to "GitHub Actions".
   `.github/workflows/site.yml` deploys the website from main.
7. After the first push to main, wait for the other workflows to pass. Then
   run Release by hand on main (Actions, "Release", "Run workflow"). It
   builds and tries the image and the binaries, and fills the Cachix cache,
   but publishes nothing. Tag only once both have passed. The tag's run is
   the first to publish.
8. After the first tag's run, the image's package on ghcr.io is private.
   Make it public under the package's settings on GitHub.

### The tap

1. Create the public repository `getkeystile/homebrew-tap`, with a README
   and an empty `Formula/` directory (a `.gitkeep` in it).
2. Create a fine-grained personal access token (or a GitHub App's token)
   for `getkeystile/homebrew-tap` only, with "Contents: Read and write", and
   an expiry you will notice. Add it to this repository as the secret
   `HOMEBREW_TAP_TOKEN`.

### The Terraform provider's repository

The Terraform and OpenTofu registries take providers from a GitHub repository
named `terraform-provider-<name>`. Its releases are tagged `vX.Y.Z` and
signed with a GPG key that the registry knows. In this repository, `v*` tags
belong to keystile. So the provider is released from its own repository,
`getkeystile/terraform-provider-keystile`, made from
`terraform-provider-keystile/` here.

That directory has everything the release needs: `.goreleaser.yml`,
`terraform-registry-manifest.json`, `LICENSE`, the registries' pages in
`docs/` (generated by `scripts/docs.sh`) and `.github/workflows/release.yml`.
GitHub runs that workflow only in the provider's repository. CI here runs
`goreleaser check` and a snapshot build on each change, and checks that
`docs/` is generated from the current schema.

The first release was on the same day as keystile 0.1.0. The Terraform
example in Getting started works only once the provider is in the
registries, and registry.terraform.io publishes a provider only once it has
a published GitHub release.

1. Create the repository `getkeystile/terraform-provider-keystile`,
   public and empty. Enable the settings in step 1 of
   [The public repository](#the-public-repository). Its vulnerabilities are
   reported to this repository (see [SECURITY.md](../SECURITY.md)).
2. Make a signing key without an expiry that would stop old releases from
   verifying. Keep its revocation certificate. Add the secrets
   `GPG_PRIVATE_KEY` and `PASSPHRASE` to the provider repository:

   ```sh
   gpg --full-generate-key   # RSA 4096
   gpg --armor --export-secret-keys <fingerprint>   # the GPG_PRIVATE_KEY secret
   gpg --armor --export <fingerprint>               # for the registries
   ```

3. Release `v0.1.0` as in
   [Each release of the Terraform provider](#each-release-of-the-terraform-provider).
4. On [registry.terraform.io](https://registry.terraform.io), sign in with
   GitHub, add the public key to the namespace, and publish the provider.
5. On the [OpenTofu registry](https://github.com/opentofu/registry), open
   the issue forms "Submit new Provider Signing Key" and "Submit new
   Provider". Fill them in on the web. The registry closes pull requests and
   issues made with `gh` or the API.

### aqua and mise

aqua has keystile: `pkgs/getkeystile/keystile/registry.yaml` was added to
[aquaproj/aqua-registry](https://github.com/aquaproj/aqua-registry) on
2026-12-16. mise does not have it yet. Its registry does not take pull
requests for new tools from outside, so propose keystile in a
[Discussion of jdx/mise](https://github.com/jdx/mise/discussions). As a rule
of thumb, mise adds tools with 5,000 or more stars on GitHub. Until then,
`mise use github:getkeystile/keystile` installs keystile from the releases.

The aqua entry as of
[c73cf46](https://github.com/aquaproj/aqua-registry/commit/c73cf46), copied
from
[`pkgs/getkeystile/keystile/registry.yaml`](https://github.com/aquaproj/aqua-registry/blob/main/pkgs/getkeystile/keystile/registry.yaml):

```yaml
packages:
  - type: github_release
    repo_owner: getkeystile
    repo_name: keystile
    description: Credential-brokering proxy for AI agents, written in OCaml
    version_constraint: "false"
    version_overrides:
      - version_constraint: "true"
        asset: keystile_{{trimV .Version}}_{{.OS}}_{{.Arch}}.{{.Format}}
        format: tar.gz
        checksum:
          type: github_release
          asset: checksums.txt
          algorithm: sha256
        github_artifact_attestations:
          signer_workflow: getkeystile/keystile/.github/workflows/release.yml
        supported_envs:
          - linux
          - darwin/arm64
```

The mise entry to propose, `registry/keystile.toml`:

```toml
backends = ["aqua:getkeystile/keystile", "github:getkeystile/keystile"]
description = "A credential-brokering proxy for AI agents"
test = { cmd = "keystile --version", expected = "{{version}}" }
```
