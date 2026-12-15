# Updating dependencies

| What | Pinned by | Updated by |
|---|---|---|
| GitHub Actions | commit SHA in `.github/workflows/` | Dependabot, weekly, releases at least 7 days old |
| Go modules of the Terraform provider | `terraform-provider-keystile/go.sum` | Dependabot, weekly, releases at least 7 days old |
| OCaml, the OCaml libraries, ocamlformat, Go, TLC | `flake.lock` (nixpkgs) | by hand, below |
| Lower bounds of the OCaml libraries | `dune-project` (generates `keystile.opam`) | by hand, when the code needs a newer version |

Dependabot does not update opam packages or Nix flakes, so the libraries
that keystile builds with come from the nixpkgs revision in `flake.lock`.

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

4. For each version that changed, look for advisories in
   [OSV](https://osv.dev) (the opam ecosystem) and in the GitHub security
   advisories of the library's repository.
5. Write the revision, the versions that changed and what was checked in the
   commit message.

## opam lower bounds

`dune-project` gives lower bounds for publishing to opam. Raise a bound when
the code starts to use something newer, then run `dune build keystile.opam`
so that the generated file follows. CI fails when `keystile.opam` and
`dune-project` disagree.

## Overlays

When nixpkgs lags behind a library that keystile needs (see
"Development environment" in [architecture.md](architecture.md#development-environment)), the flake builds the
newer version in an overlay. Remove the overlay once nixpkgs catches up.
