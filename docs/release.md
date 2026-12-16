# Releasing

Nothing is published until an owner pushes a tag. The workflows build and
check on pull requests; the steps below are done by hand.

## The public repository

keystile is published from `getkeystile/keystile`, a public repository that
the owner makes from this repository's main as one commit, once the pull
requests for the first release are merged. It has to be public before the
first tag: on GitHub Free, Pro and Team, artifact attestations work only in
public repositories (a private one needs GitHub Enterprise Cloud; see
[Using artifact attestations](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations)),
and `release.yml` pushes the image before it attests it.

Once the repository exists, before the first tag:

1. Under Settings, "Advanced Security", enable:
   - secret scanning, with push protection;
   - private vulnerability reporting, which [SECURITY.md](../SECURITY.md)
     points to;
   - Dependabot alerts (`.github/dependabot.yml` only sets up the version
     updates).
2. Add the secret of the next section to it, `HOMEBREW_TAP_TOKEN`, and
   that of [the Cachix cache](#the-cachix-cache), `CACHIX_AUTH_TOKEN`.
3. Under Settings, "General", enable Discussions, and keep only a Q&A
   category in it. `.github/ISSUE_TEMPLATE/config.yml` sends questions
   there.
4. Under Settings, "Pages", set the source to "GitHub Actions":
   `.github/workflows/site.yml` deploys the website from main.
5. After the first push to main, wait for the other workflows to pass, then
   run Release by hand on main (Actions, "Release", "Run workflow"). It
   builds and tries the image and the binaries, and fills the Cachix cache,
   but publishes nothing. Tag only once both have passed: the tag's run is
   the first to publish.

## The Homebrew tap

Once, before the first release:

1. Create the public repository `getkeystile/homebrew-tap`, with a README
   and an empty `Formula/` directory (a `.gitkeep` in it).
2. Create a fine-grained personal access token (or a GitHub App's token)
   for `getkeystile/homebrew-tap` only, with "Contents: Read and write", and
   an expiry you will notice. Add it to this repository as the secret
   `HOMEBREW_TAP_TOKEN`. When it expires, the Homebrew workflow fails and
   the formula stays at the previous version: renew it and re-run the
   workflow.

## keystile (the server and the CLI)

The version is in `lib/keystile.ml`; `keystile --version`, the Nix package and
the container image take it from there.

1. Open a pull request that sets the version in `lib/keystile.ml`, and merge it.
2. Once the Release run of the merge on main has passed (it fills the
   Cachix cache), tag the merge commit and push the tag:

   ```sh
   git tag -s v0.1.0 -m v0.1.0
   git push origin v0.1.0
   ```

   For the first release, the version is set before `getkeystile/keystile` is
   made: tag its one commit, once step 5 of
   [The public repository](#the-public-repository) has passed.

3. `.github/workflows/release.yml` checks that the tag is the version, and:
   - builds the static binaries (`nix build .#archive`) on macOS arm64 and
     Linux amd64 and arm64, and tries each without Nix (`--version`,
     `init`, `doctor`);
   - builds the container image of the Linux binary with Nix on amd64 and
     arm64, tries it (`init`, then the server answers), and pushes it as
     `ghcr.io/getkeystile/keystile:0.1.0-amd64` or `-arm64`;
   - once all of them have passed, joins the two as
     `ghcr.io/getkeystile/keystile:0.1.0`, and attests the image's
     provenance;
   - writes `checksums.txt`, attests the archives' provenance, and makes a
     **draft** GitHub release with
     `keystile_0.1.0_darwin_arm64.tar.gz`, `keystile_0.1.0_linux_amd64.tar.gz`,
     `keystile_0.1.0_linux_arm64.tar.gz`, `install.sh` (the install script
     from the tagged commit) and `checksums.txt`. Each archive holds
     `keystile`, `LICENSE`, `THIRD_PARTY_LICENSES` (the licenses of the
     libraries linked in, from `nix build .#licenses`) and `README.md`; the
     image holds the two licenses, and `CA_CERTIFICATES` (the MPL-2.0 of the
     CA certificates), in `/usr/share/doc/keystile`. The Linux
     builds come from the Cachix cache (below); without it they take
     25 to 40 minutes.
4. The first push creates the package as private. Make it public once under
   the package's settings on GitHub.
5. Write the release notes in the draft release on GitHub, check its files,
   and publish it:

   ```sh
   gh release edit v0.1.0 --notes-file notes.md --draft=false
   ```

   Publishing it runs `.github/workflows/homebrew.yml`, which writes the
   formula from the release's `checksums.txt`
   (`scripts/homebrew-formula.sh`) and pushes it to
   `getkeystile/homebrew-tap` with the `HOMEBREW_TAP_TOKEN` secret. It
   leaves the tap alone when a newer version is already published.
6. Check the image and a binary:

   ```sh
   gh attestation verify oci://ghcr.io/getkeystile/keystile:0.1.0 --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
   docker run --rm ghcr.io/getkeystile/keystile:0.1.0 --version
   gh release download v0.1.0 --repo getkeystile/keystile --pattern 'keystile_0.1.0_darwin_arm64.tar.gz' --pattern checksums.txt
   shasum -a 256 --check --ignore-missing checksums.txt
   gh attestation verify keystile_0.1.0_darwin_arm64.tar.gz --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
   ```

   and the Homebrew formula, on a Mac:

   ```sh
   brew update && brew install getkeystile/tap/keystile && brew test keystile
   brew audit --strict --online getkeystile/tap/keystile
   ```

The binaries are built with Nix, with OpenSSL, GMP, SQLite, libpq (without
Kerberos) and libev linked statically (on Linux with musl); see
[ADR 020](adr/020-release-static-binaries-built-with-nix.md). The image
holds the Linux binary, the CA certificates and the licenses, nothing else
([ADR 032](adr/032-build-the-image-from-the-static-binary.md)), and is
published on ghcr.io only
([ADR 034](adr/034-publish-the-image-on-ghcr-only.md)). There is no
macOS binary for Intel: nixpkgs no longer builds for `x86_64-darwin`. A fix
to OpenSSL in nixpkgs reaches the binaries only with a new release.

## The Cachix cache

Little of the static Linux build is in cache.nixos.org: musl, OCaml and the
libraries are built from source, which takes 25 to 40 minutes per job.
The Release workflow reads them from the public Cachix cache
[`getkeystile`](https://getkeystile.cachix.org), on the free plan for open
source.

- Runs on main and on tags write to it: the push to main that changes the
  build (`flake.nix`, `flake.lock`, `lib/keystile.ml` or `release.yml`)
  fills it, so the tag's run finds everything but keystile itself. Pull
  requests only read it: one that changes the build builds what the cache
  does not have. A pull request from a branch of this repository could
  still write with the token by changing the workflow, so before giving
  anyone else write access, move the token to the secret of an Environment
  limited to main and `v*` tags.
- keystile's own paths are not written: they change with every commit.
  `pushFilter` leaves out those with `keystile` in the name and the
  image's `layers.json` and `excludePaths`, the only other paths whose
  closures hold keystile (Cachix pushes whole closures).
- The token is the repository secret `CACHIX_AUTH_TOKEN`, a token of the
  cache that can write. Pull requests from forks get no secrets.
- The cache holds 5 GB. Past that, Cachix removes the paths used least
  recently, and the next run on main writes them again. One nixpkgs
  revision takes about 0.7 GB for both architectures.
- See [ADR 036](adr/036-cache-the-linux-release-build-on-cachix.md).

## aqua and mise

After the first release, so that the registries can check a real one:

1. Open a pull request to
   [aquaproj/aqua-registry](https://github.com/aquaproj/aqua-registry)
   that adds `pkgs/getkeystile/keystile/registry.yaml`, following its
   contributing guide (it scaffolds the file from the release). The entry
   comes down to:

   ```yaml
   packages:
     - type: github_release
       repo_owner: getkeystile
       repo_name: keystile
       description: A credential-brokering proxy for AI agents
       asset: keystile_{{trimV .Version}}_{{.OS}}_{{.Arch}}.tar.gz
       format: tar.gz
       supported_envs:
         - darwin/arm64
         - linux
       checksum:
         type: github_release
         asset: checksums.txt
         algorithm: sha256
       github_artifact_attestations:
         signer_workflow: getkeystile/keystile/.github/workflows/release.yml
   ```

2. Once it is merged, open a pull request to
   [jdx/mise](https://github.com/jdx/mise) that adds
   `registry/keystile.toml`:

   ```toml
   backends = ["aqua:getkeystile/keystile", "github:getkeystile/keystile"]
   description = "A credential-brokering proxy for AI agents"
   test = { cmd = "keystile --version", expected = "{{version}}" }
   ```

   mise may turn away a tool that few people use yet. Until it is in the
   registry, `mise use github:getkeystile/keystile` installs it from the
   releases.

## The Terraform provider

The Terraform and OpenTofu registries take providers from a GitHub repository
named `terraform-provider-<name>` whose releases are tagged `vX.Y.Z` and
signed with a GPG key that the registry knows. In this repository, `v*` tags
belong to keystile, so the provider is released from its own repository,
`getkeystile/terraform-provider-keystile`, made from
`terraform-provider-keystile/` here. That directory has everything the release
needs: `.goreleaser.yml`, `terraform-registry-manifest.json`, `LICENSE`, the
registries' pages in `docs/` (generated by `scripts/docs.sh`) and
`.github/workflows/release.yml` (which GitHub runs only in that repository).
CI here runs `goreleaser check` and a snapshot build on each change, and checks
that `docs/` is generated from the current schema.

The first release, on the same day as keystile 0.1.0: the Terraform example
in Getting started (`site/src/content/docs/start/getting-started.md`) works only once the provider is in the registries, and
registry.terraform.io publishes a provider only once it has a published
GitHub release.

1. Create the repository `getkeystile/terraform-provider-keystile`,
   public and empty, and enable the settings in step 1 of "The public
   repository" above when you create it. Its vulnerabilities are reported to
   this repository (see [SECURITY.md](../SECURITY.md)).
2. Make a signing key without an expiry that would stop old releases from
   verifying, keep its revocation certificate, and add the secrets
   `GPG_PRIVATE_KEY` and `PASSPHRASE` to the provider repository:

   ```sh
   gpg --full-generate-key   # RSA 4096
   gpg --armor --export-secret-keys <fingerprint>   # the GPG_PRIVATE_KEY secret
   gpg --armor --export <fingerprint>               # for the registries
   ```

3. Push the directory's history to the provider repository (step 2 of
   "Each release" below).
4. Tag `main` there with `v0.1.0` and push the tag (step 3).
5. Check the draft release that its workflow makes, and publish it (step 4).
6. On [registry.terraform.io](https://registry.terraform.io), sign in with
   GitHub, add the public key to the namespace, and publish the provider.
7. On the [OpenTofu registry](https://github.com/opentofu/registry), open
   the issue forms "Submit new Provider Signing Key" and "Submit new
   Provider". Fill them in on the web: the registry closes pull requests and
   issues made with `gh` or the API.

Each release:

1. Merge the provider's changes here.
2. Push the directory's history to the provider repository:

   ```sh
   git subtree split --prefix terraform-provider-keystile -b provider-release
   git push git@github.com:getkeystile/terraform-provider-keystile.git provider-release:main
   ```

3. In the provider repository, tag `main` and push the tag:

   ```sh
   git tag -s v0.1.0 -m v0.1.0 && git push origin v0.1.0
   ```

4. Its release workflow builds the provider for Linux, macOS, Windows and
   FreeBSD with GoReleaser, signs the checksums, and makes a **draft** GitHub
   release. Check the files and publish it; the registries pick up published
   releases.

## opam

`keystile.opam` is generated from `dune-project`. Publishing to
opam-repository (`opam publish`) is left for later.
