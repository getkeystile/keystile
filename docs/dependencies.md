# Updating dependencies

| What | Pinned by | Updated by |
|---|---|---|
| GitHub Actions | commit SHA in `.github/workflows/` and `terraform-provider-keystile/.github/workflows/` | Dependabot, weekly, releases at least 7 days old |
| Go modules of the Terraform provider | `terraform-provider-keystile/go.sum` | Dependabot, weekly, releases at least 7 days old |
| Go that builds the provider's release | `terraform-provider-keystile/.go-version` | by hand, before each release: Dependabot does not raise it |
| npm packages of the website | `site/package-lock.json`, with exact versions in `site/package.json` | Dependabot, weekly, releases at least 7 days old; by hand, [below](#the-websites-npm-packages) |
| OCaml, the OCaml libraries, ocamlformat, Go, TLC, Node | `flake.lock` (nixpkgs) | by hand, below |
| Lower bounds of the OCaml libraries | `dune-project` (generates `keystile.opam`) | by hand, when the code needs a newer version |

Dependabot does not update opam packages or Nix flakes, so the libraries
that keystile builds with come from the nixpkgs revision in `flake.lock`.

Dependabot opens one pull request a week for each ecosystem's minor and patch
updates, and one for each major update (`groups` in
[.github/dependabot.yml](../.github/dependabot.yml)). The groups hold version
updates only: security updates do not wait for the cooldown, and come in
pull requests of their own. Renovate was considered and not taken: nixpkgs
is updated by hand anyway, and Dependabot fixes vulnerabilities better, so it
would gain little.

## nixpkgs

1. Update the lock and look at what changed:

   ```sh
   nix flake update nixpkgs
   nix build --print-build-logs
   git diff flake.lock
   ```

2. Use a nixpkgs revision that is at least 7 days old (`lastModified` in
   `flake.lock`), unless the update fixes a vulnerability.
3. Compare the versions of the libraries that keystile uses before and
   after, for example:

   ```sh
   nix eval --json .#packages.x86_64-linux.default.propagatedBuildInputs \
     --apply 'map (p: p.name)'
   ```

   Compare `buildInputs` in the same way: OpenSSL, which computes scrypt, is
   there.

4. For each version that changed, look for advisories in
   [OSV](https://osv.dev) (the opam ecosystem) and in the GitHub security
   advisories of the library's repository.
5. Write the revision, the versions that changed and what was checked in the
   commit message.

## The website's npm packages

The website (`site/`) is built with Astro and its theme Starlight (both
MIT), and `starlight-llms-txt` (MIT) writes its `llms.txt` and
`llms-full.txt`. They are used only to build the site: nothing of them is in
the `keystile` binary, the container image or `THIRD_PARTY_LICENSES`. The
published site holds the HTML and CSS they write, the small scripts of
Starlight and Expressive Code (the theme switch, the table of contents, the
copy buttons), and the search of Pagefind (MIT) with its index.

`npm ci` installs about 400 packages from `site/package-lock.json`. Most are
MIT, ISC, BSD or Apache-2.0; besides those, the build uses:

- MPL-2.0: `lightningcss`, which Vite uses for CSS, and its binary for the
  platform.
- BlueOak-1.0.0: `lru-cache`, `sax`, `common-ancestor-path`.
- CC0-1.0: `mdn-data`.
- LGPL-3.0-or-later: the libvips binaries of `sharp` (`@img/sharp-libvips-*`),
  optional dependencies of Astro. `npm ci` installs `sharp` and the binary
  for the platform, but the site does not call it: images are served as they
  are (`passthroughImageService` in `site/astro.config.mjs`).

To update by hand, in `nix develop .#site`, from `site/`:

1. Pick a version at least 7 days old, unless it fixes a vulnerability, and
   install it with the date, so that its dependencies are as old too:
   `npm install --before=<date> <package>@<version>`. `.npmrc` saves exact
   versions.
2. Look at `git diff package-lock.json`: new packages, and their licenses.
3. Look for advisories of every package in the lock in [OSV](https://osv.dev)
   (the npm ecosystem), for example with `npm audit` and the
   [querybatch](https://google.github.io/osv.dev/post-v1-querybatch/) API.
4. `npm run build`, and look at the site with `npm run preview`.
5. Write the versions and what was checked in the commit message.

Dependabot's cooldown holds back only the packages it updates: the new
dependencies that an update brings are the latest when it opens the pull
request. In its pull requests too, look at `git diff package-lock.json` and
at when each new package was published, as in steps 2 and 3.

`overrides` in `site/package.json` raises packages that their parents hold
back. `svgo` 4.1.0, which Astro depends on, holds back two:

- `css-what` at 8.1.0 fixes GHSA-4x64-245j-54h4, GHSA-2xp8-p559-r942 and
  GHSA-9j36-46c5-8qff; `svgo` asks for `^7.0.0`. The only breaking change of
  css-what 8.0.0 is being ESM only, and `svgo` imports it as ESM.
- `css-select` at 7.0.0 brings `domutils` 4.1.2, which fixes
  GHSA-42h4-gpjh-8xhf, GHSA-67qx-9g9r-35qr, GHSA-f3vc-4w2g-4762,
  GHSA-5pwf-qwq7-cwxj, GHSA-pvqx-4ghw-x6gp and GHSA-qx47-vpjg-465w; `svgo`
  asks for `^6.0.0`, which needs `domutils` 3. `domutils` is not raised
  alone: version 4 no longer exports `isTag`, which the default adapter of
  css-select 6 uses. Two advisories about slow matching, CVE-2026-156578 and
  CVE-2026-160132, remain in css-select 6.0.0 and 7.0.0, with no fixed version
  yet; `npm audit` does not list them. The build does not run `svgo`, since the
  site sets no `svgOptimizer`. Raise the override when a fixed version is out.

Drop both when `svgo` asks for `css-select` `^7.0.0` and `css-what` `^8.1.0`
itself.

## opam lower bounds

`dune-project` gives lower bounds for publishing to opam. Raise a bound when
the code starts to use something newer, then run `dune build keystile.opam`
so that the generated file follows. CI fails when `keystile.opam` and
`dune-project` disagree.

## Overlays

When nixpkgs lags behind a library that keystile needs, the flake builds the
newer version in an overlay. Remove the overlay once nixpkgs catches up.
There is none now.
