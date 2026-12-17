#!/bin/sh
# Writes the Homebrew formula of a keystile release to standard output, from
# the release's checksums.txt:
#
#   scripts/homebrew-formula.sh 0.2.0 checksums.txt > Formula/keystile.rb
#
# .github/workflows/homebrew.yml runs it when a release is published, and
# pushes the formula to getkeystile/homebrew-tap.

set -eu

[ $# -eq 2 ] || {
  echo "usage: $0 VERSION CHECKSUMS" >&2
  exit 2
}
version=$1
checksums=$2

case $version in
  *[!0-9.]* | '' | .* | *.)
    echo "$0: not a version: $version" >&2
    exit 2
    ;;
esac

base=https://github.com/getkeystile/keystile/releases/download/v$version

sha() {
  f=keystile_${version}_$1.tar.gz
  s=$(awk -v f="$f" '$2 == f || $2 == "*" f { print $1 }' "$checksums")
  case $s in
    '')
      echo "$0: $checksums has no checksum for $f" >&2
      exit 1
      ;;
    *[!0-9a-f]*)
      echo "$0: the checksum of $f is not SHA-256" >&2
      exit 1
      ;;
  esac
  [ ${#s} -eq 64 ] || {
    echo "$0: the checksum of $f is not SHA-256" >&2
    exit 1
  }
  echo "$s"
}

darwin_arm64=$(sha darwin_arm64)
linux_amd64=$(sha linux_amd64)
linux_arm64=$(sha linux_arm64)

cat << RUBY
# Written by scripts/homebrew-formula.sh in getkeystile/keystile for each
# release; changes made here are replaced by the next one.
class Keystile < Formula
  desc "Credential-brokering proxy for AI agents"
  homepage "https://github.com/getkeystile/keystile"
  version "$version"
  license "MIT"

  on_macos do
    depends_on arch: :arm64

    on_arm do
      url "$base/keystile_${version}_darwin_arm64.tar.gz"
      sha256 "$darwin_arm64"
    end
  end

  on_linux do
    on_intel do
      url "$base/keystile_${version}_linux_amd64.tar.gz"
      sha256 "$linux_amd64"
    end

    on_arm do
      url "$base/keystile_${version}_linux_arm64.tar.gz"
      sha256 "$linux_arm64"
    end
  end

  def install
    bin.install "keystile"
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/keystile --version").strip
  end
end
RUBY
