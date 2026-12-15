#!/bin/sh
# Installs keystile from its GitHub releases, for macOS on Apple silicon and
# Linux on amd64 and arm64:
#
#   curl -fsSL https://github.com/getkeystile/keystile/releases/latest/download/install.sh | sh
#
# KEYSTILE_VERSION    the version to install (default: the latest release)
# KEYSTILE_INSTALL_DIR where to put keystile (default: /usr/local/bin if it
#                     can be written, otherwise ~/.local/bin)
#
# The archive is checked against the release's checksums.txt, and, when gh
# is installed and logged in, its provenance with gh attestation verify. The
# script never runs sudo.

set -eu

# In a function, called on the last line: if the download of this script
# stops part way, sh reads only definitions and runs nothing.
main() {
  repo=getkeystile/keystile
  releases=https://github.com/$repo/releases

  say() { printf 'keystile install: %s\n' "$*" >&2; }
  fail() {
    say "$*"
    exit 1
  }
  has() { command -v "$1" > /dev/null 2>&1; }

  has curl || fail "needs curl"
  has tar || fail "needs tar"

  # The platform, in the names of the release's archives.
  os=$(uname -s)
  arch=$(uname -m)
  case $os in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    *) fail "no keystile binary for $os; see https://github.com/$repo/blob/main/docs/deployment.md#getting-keystile" ;;
  esac
  case $arch in
    x86_64 | amd64) arch=amd64 ;;
    arm64 | aarch64) arch=arm64 ;;
    *) fail "no keystile binary for $arch; see https://github.com/$repo/blob/main/docs/deployment.md#getting-keystile" ;;
  esac
  # A shell under Rosetta says x86_64 on Apple silicon.
  if [ "$os/$arch" = darwin/amd64 ] \
    && [ "$(sysctl -n sysctl.proc_translated 2> /dev/null || true)" = 1 ]; then
    arch=arm64
  fi
  if [ "$os/$arch" = darwin/amd64 ]; then
    fail "no keystile binary for macOS on Intel; use the container image (see https://github.com/$repo/blob/main/docs/deployment.md#getting-keystile)"
  fi

  version=${KEYSTILE_VERSION:-}
  version=${version#v}
  if [ -z "$version" ]; then
    # .../releases/latest redirects to .../releases/tag/vX.Y.Z.
    latest=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$releases/latest") \
      || fail "cannot find the latest release at $releases"
    version=${latest##*/v}
    case $version in
      '' | */*) fail "cannot find the latest release at $releases" ;;
    esac
  fi

  archive=keystile_${version}_${os}_${arch}.tar.gz
  base=$releases/download/v$version

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT INT TERM

  say "downloading $archive"
  curl -fsSL -o "$tmp/$archive" "$base/$archive" \
    || fail "cannot download $base/$archive"
  curl -fsSL -o "$tmp/checksums.txt" "$base/checksums.txt" \
    || fail "cannot download $base/checksums.txt"

  if has sha256sum; then
    sum=$(sha256sum "$tmp/$archive" | cut -d ' ' -f 1)
  elif has shasum; then
    sum=$(shasum -a 256 "$tmp/$archive" | cut -d ' ' -f 1)
  else
    fail "needs sha256sum or shasum to check the download"
  fi
  expected=$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1 }' "$tmp/checksums.txt")
  [ -n "$expected" ] || fail "checksums.txt has no line for $archive"
  [ "$sum" = "$expected" ] || fail "the checksum of $archive does not match checksums.txt"
  say "checksum ok"

  if has gh && gh auth status > /dev/null 2>&1; then
    gh attestation verify "$tmp/$archive" --repo "$repo" \
      --signer-workflow "$repo/.github/workflows/release.yml" > /dev/null \
      || fail "gh attestation verify failed for $archive"
    say "attestation ok"
  else
    say "not checking the attestation: gh is not installed or not logged in"
  fi

  tar -xzf "$tmp/$archive" -C "$tmp" keystile

  dir=${KEYSTILE_INSTALL_DIR:-}
  if [ -z "$dir" ]; then
    if [ -d /usr/local/bin ] && [ -w /usr/local/bin ]; then
      dir=/usr/local/bin
    else
      [ -n "${HOME:-}" ] || fail "set KEYSTILE_INSTALL_DIR: HOME is not set"
      dir=$HOME/.local/bin
    fi
  fi
  mkdir -p "$dir" 2> /dev/null || fail "cannot create $dir; choose another with KEYSTILE_INSTALL_DIR"
  [ -w "$dir" ] || fail "cannot write to $dir; choose another with KEYSTILE_INSTALL_DIR"

  # Replaced in one step, so that a keystile running from there keeps working.
  trap 'rm -rf "$tmp" "$dir/.keystile.$$"' EXIT INT TERM
  cp "$tmp/keystile" "$dir/.keystile.$$"
  chmod 755 "$dir/.keystile.$$"
  mv -f "$dir/.keystile.$$" "$dir/keystile"

  v=$("$dir/keystile" --version) || fail "the installed keystile does not run"
  say "installed keystile $v in $dir"
  case ":${PATH:-}:" in
    *":$dir:"*) ;;
    *) say "$dir is not on your PATH; add it, or run $dir/keystile" ;;
  esac
}

main "$@"
