The formula of a release takes each archive's checksum from checksums.txt.

  $ formula=$PWD/../../scripts/homebrew-formula.sh
  $ a=$(printf 'a%.0s' $(seq 64)); b=$(printf 'b%.0s' $(seq 64)); c=$(printf 'c%.0s' $(seq 64))
  $ cat > checksums.txt <<EOF2
  > $a  keystile_1.2.3_darwin_arm64.tar.gz
  > $b  keystile_1.2.3_linux_amd64.tar.gz
  > $c  keystile_1.2.3_linux_arm64.tar.gz
  > dddd  install.sh
  > EOF2
  $ sh "$formula" 1.2.3 checksums.txt
  # Written by scripts/homebrew-formula.sh in getkeystile/keystile for each
  # release; changes made here are replaced by the next one.
  class Keystile < Formula
    desc "Credential-brokering proxy for AI agents"
    homepage "https://github.com/getkeystile/keystile"
    version "1.2.3"
    license "MIT"
  
    on_macos do
      depends_on arch: :arm64
  
      on_arm do
        url "https://github.com/getkeystile/keystile/releases/download/v1.2.3/keystile_1.2.3_darwin_arm64.tar.gz"
        sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      end
    end
  
    on_linux do
      on_intel do
        url "https://github.com/getkeystile/keystile/releases/download/v1.2.3/keystile_1.2.3_linux_amd64.tar.gz"
        sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      end
  
      on_arm do
        url "https://github.com/getkeystile/keystile/releases/download/v1.2.3/keystile_1.2.3_linux_arm64.tar.gz"
        sha256 "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
      end
    end
  
    def install
      bin.install "keystile"
    end
  
    test do
      assert_equal version.to_s, shell_output("#{bin}/keystile --version").strip
    end
  end

A missing archive, a checksum that is not SHA-256, or a version that is not
one, writes nothing.

  $ grep -v linux_arm64 checksums.txt > partial.txt
  $ sh "$formula" 1.2.3 partial.txt
  $TESTCASE_ROOT/../../scripts/homebrew-formula.sh: partial.txt has no checksum for keystile_1.2.3_linux_arm64.tar.gz
  [1]
  $ sh "$formula" '1.2.3"; system "x' checksums.txt
  $TESTCASE_ROOT/../../scripts/homebrew-formula.sh: not a version: 1.2.3"; system "x
  [2]
  $ q='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"`'
  $ echo ${#q}
  64
  $ sed "s/^c* /$q /" checksums.txt > quoted.txt
  $ sh "$formula" 1.2.3 quoted.txt
  $TESTCASE_ROOT/../../scripts/homebrew-formula.sh: the checksum of keystile_1.2.3_linux_arm64.tar.gz is not SHA-256
  [1]
