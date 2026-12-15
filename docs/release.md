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
2. Add the secrets of the next two sections to it: `HOMEBREW_TAP_TOKEN`,
   `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`.
3. Under Settings, "General", enable Discussions, and keep only a Q&A
   category in it. `.github/ISSUE_TEMPLATE/config.yml` sends questions
   there.
4. After the first push to main, wait for the other workflows to pass, then
   run Release by hand on main (Actions, "Release", "Run workflow"). It
   builds and tries the image and the binaries, and pushes nothing. Tag only
   once both have passed: the tag's run is the first to push.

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

## Docker Hub

The image is also on Docker Hub as `getkeystile/keystile`, copied from
ghcr.io by digest. Once, before the first release:

1. Create the Docker Hub organization `getkeystile` and, in it, the public
   repository `keystile`.
2. Create a token that can push to `getkeystile/keystile`, and add it to
   this repository as the secret `DOCKERHUB_TOKEN`:
   - with Docker Team or Business, an organization access token with image
     push for that repository only; `DOCKERHUB_USERNAME` is the
     organization's name, `getkeystile`;
   - otherwise, a personal access token ("Read & Write") of an account in
     the organization; `DOCKERHUB_USERNAME` is that account's name. It is
     not limited to one repository, so use an account that has nothing else
     to push to.
3. Apply to the
   [Docker-Sponsored Open Source program](https://www.docker.com/community/open-source/application/).
   Without it, people who pull anonymously share Docker Hub's limit of 100
   pulls per 6 hours per address; with it, pulls of the image are not
   limited.

## keystile (the server and the CLI)

The version is in `lib/keystile.ml`; `keystile --version`, the Nix package and
the container image take it from there.

1. Open a pull request that sets the version in `lib/keystile.ml`, and merge it.
2. Tag the merge commit and push the tag:

   ```sh
   git tag -s v0.1.0 -m v0.1.0
   git push origin v0.1.0
   ```

   For the first release, the version is set before `getkeystile/keystile` is
   made: tag its one commit, once step 4 of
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
     provenance; then copies it, with the same digest, to
     `docker.io/getkeystile/keystile:0.1.0` with the `DOCKERHUB_USERNAME`
     and `DOCKERHUB_TOKEN` secrets, and attests it there too;
   - writes `checksums.txt`, attests the archives' provenance, and makes a
     **draft** GitHub release with
     `keystile_0.1.0_darwin_arm64.tar.gz`, `keystile_0.1.0_linux_amd64.tar.gz`,
     `keystile_0.1.0_linux_arm64.tar.gz`, `install.sh` (the install script
     from the tagged commit) and `checksums.txt`. Each archive holds
     `keystile`, `LICENSE`, `THIRD_PARTY_LICENSES` (the licenses of the
     libraries linked in, from `nix build .#licenses`) and `README.md`; the
     image holds the two licenses, and `CA_CERTIFICATES` (the MPL-2.0 of the
     CA certificates), in `/usr/share/doc/keystile`. The Linux
     builds take long: nothing of them is in cache.nixos.org.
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
   gh attestation verify oci://docker.io/getkeystile/keystile:0.1.0 --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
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
([ADR 032](adr/032-build-the-image-from-the-static-binary.md)). There is no
macOS binary for Intel: nixpkgs no longer builds for `x86_64-darwin`. A fix
to OpenSSL in nixpkgs reaches the binaries only with a new release.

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
in `docs/getting-started.md` works only once the provider is in the registries, and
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
