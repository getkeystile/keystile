install.sh downloads a release's archive for this platform, checks it
against checksums.txt, and puts keystile in a directory. Here curl serves a
fake release from a directory, uname says what the test asks for, and the
PATH holds only the tools that the script needs, without gh.

  $ script=$PWD/../../install.sh
  $ mkdir tools releases
  $ for t in sh tar gzip awk cut mktemp cp chmod mv rm mkdir cat sha256sum shasum perl; do
  >   if p=$(command -v $t); then ln -s "$p" tools/$t; fi
  > done
  $ cat > tools/uname <<'SH'
  > #!/bin/sh
  > case $1 in -s) echo "$FAKE_OS" ;; -m) echo "$FAKE_ARCH" ;; esac
  > SH
  $ cat > tools/curl <<'SH'
  > #!/bin/sh
  > # -I: the redirect of .../releases/latest. Otherwise: -o FILE URL.
  > out=; url=; head=
  > while [ $# -gt 0 ]; do
  >   case $1 in
  >     -o) out=$2; shift ;;
  >     -w) shift ;;
  >     -*I*) head=1 ;;
  >     -*) ;;
  >     *) url=$1 ;;
  >   esac
  >   shift
  > done
  > if [ -n "$head" ]; then
  >   printf 'https://github.com/getkeystile/keystile/releases/tag/v%s' "$FAKE_LATEST"
  >   exit 0
  > fi
  > f=$FAKE_RELEASES/${url#https://github.com/getkeystile/keystile/releases/download/}
  > [ -f "$f" ] || exit 22
  > cp "$f" "$out"
  > SH
  $ chmod +x tools/uname tools/curl

A release 1.2.3 whose keystile prints its version.

  $ release() {
  >   mkdir -p releases/v$1 files
  >   printf '#!/bin/sh\necho %s\n' "$1" > files/keystile
  >   chmod +x files/keystile
  >   for p in darwin_arm64 linux_amd64 linux_arm64; do
  >     tar -czf releases/v$1/keystile_$1_$p.tar.gz -C files keystile
  >   done
  >   (cd releases/v$1 && if command -v sha256sum > /dev/null; then sha256sum *.tar.gz; else shasum -a 256 *.tar.gz; fi > checksums.txt)
  > }
  $ release 1.2.3
  $ export FAKE_RELEASES=$PWD/releases FAKE_LATEST=1.2.3
  $ install() { env PATH=$PWD/tools HOME=$PWD/home sh "$script"; }

The latest release, on Linux amd64.

  $ FAKE_OS=Linux FAKE_ARCH=x86_64 KEYSTILE_INSTALL_DIR=out install
  keystile install: downloading keystile_1.2.3_linux_amd64.tar.gz
  keystile install: checksum ok
  keystile install: not checking the attestation: gh is not installed or not logged in
  keystile install: installed keystile 1.2.3 in out
  keystile install: out is not on your PATH; add it, or run out/keystile
  $ out/keystile
  1.2.3

A version given, with or without the v, on macOS arm64 and Linux arm64.

  $ release 1.0.0
  $ FAKE_OS=Darwin FAKE_ARCH=arm64 KEYSTILE_VERSION=v1.0.0 KEYSTILE_INSTALL_DIR=out install 2>&1 | grep -e downloading -e "installed keystile"
  keystile install: downloading keystile_1.0.0_darwin_arm64.tar.gz
  keystile install: installed keystile 1.0.0 in out
  $ FAKE_OS=Linux FAKE_ARCH=aarch64 KEYSTILE_VERSION=1.0.0 KEYSTILE_INSTALL_DIR=out install 2>&1 | grep -e downloading -e "installed keystile"
  keystile install: downloading keystile_1.0.0_linux_arm64.tar.gz
  keystile install: installed keystile 1.0.0 in out

An archive that does not match checksums.txt is not installed.

  $ cp releases/v1.0.0/keystile_1.0.0_linux_amd64.tar.gz releases/v1.2.3/keystile_1.2.3_linux_amd64.tar.gz
  $ FAKE_OS=Linux FAKE_ARCH=x86_64 KEYSTILE_INSTALL_DIR=bad install
  keystile install: downloading keystile_1.2.3_linux_amd64.tar.gz
  keystile install: the checksum of keystile_1.2.3_linux_amd64.tar.gz does not match checksums.txt
  [1]
  $ grep -v linux_amd64 releases/v1.2.3/checksums.txt > c && mv c releases/v1.2.3/checksums.txt
  $ FAKE_OS=Linux FAKE_ARCH=x86_64 KEYSTILE_INSTALL_DIR=bad install
  keystile install: downloading keystile_1.2.3_linux_amd64.tar.gz
  keystile install: checksums.txt has no line for keystile_1.2.3_linux_amd64.tar.gz
  [1]
  $ test -e bad || echo nothing installed
  nothing installed

A version that does not exist.

  $ FAKE_OS=Linux FAKE_ARCH=x86_64 KEYSTILE_VERSION=9.9.9 KEYSTILE_INSTALL_DIR=out install
  keystile install: downloading keystile_9.9.9_linux_amd64.tar.gz
  keystile install: cannot download https://github.com/getkeystile/keystile/releases/download/v9.9.9/keystile_9.9.9_linux_amd64.tar.gz
  [1]

With gh installed and logged in, a failed attestation stops the install, and
the attestation is checked for this repository's release workflow.

  $ cat > tools/gh <<'SH'
  > #!/bin/sh
  > case $1 in
  >   auth) exit 0 ;;
  >   attestation) echo "$@" > "$GH_ARGS"; exit 1 ;;
  > esac
  > SH
  $ chmod +x tools/gh
  $ FAKE_OS=Linux FAKE_ARCH=aarch64 KEYSTILE_VERSION=1.0.0 KEYSTILE_INSTALL_DIR=attest GH_ARGS=$PWD/gh-args install
  keystile install: downloading keystile_1.0.0_linux_arm64.tar.gz
  keystile install: checksum ok
  keystile install: gh attestation verify failed for keystile_1.0.0_linux_arm64.tar.gz
  [1]
  $ test -e attest || echo nothing installed
  nothing installed
  $ cut -d ' ' -f 1,2,4- gh-args
  attestation verify --repo getkeystile/keystile --signer-workflow getkeystile/keystile/.github/workflows/release.yml
  $ mv tools/gh gh.off

A shell under Rosetta (uname says x86_64 on a Mac that runs arm64) gets the
arm64 binary.

  $ cat > tools/sysctl <<'SH'
  > #!/bin/sh
  > [ "$2" = sysctl.proc_translated ] && echo 1
  > SH
  $ chmod +x tools/sysctl
  $ FAKE_OS=Darwin FAKE_ARCH=x86_64 KEYSTILE_VERSION=1.0.0 KEYSTILE_INSTALL_DIR=out install 2>&1 | grep -e downloading -e "installed keystile"
  keystile install: downloading keystile_1.0.0_darwin_arm64.tar.gz
  keystile install: installed keystile 1.0.0 in out
  $ mv tools/sysctl sysctl.off

Platforms without a binary.

  $ FAKE_OS=Darwin FAKE_ARCH=x86_64 install
  keystile install: no keystile binary for macOS on Intel; use the container image (see https://github.com/getkeystile/keystile/blob/main/docs/deployment.md#getting-keystile)
  [1]
  $ FAKE_OS=MINGW64_NT-10.0 FAKE_ARCH=x86_64 install
  keystile install: no keystile binary for MINGW64_NT-10.0; see https://github.com/getkeystile/keystile/blob/main/docs/deployment.md#getting-keystile
  [1]
  $ FAKE_OS=Linux FAKE_ARCH=riscv64 install
  keystile install: no keystile binary for riscv64; see https://github.com/getkeystile/keystile/blob/main/docs/deployment.md#getting-keystile
  [1]

A directory that cannot be written is refused; sudo is not run.

  $ mkdir locked && chmod 555 locked
  $ FAKE_OS=Linux FAKE_ARCH=x86_64 KEYSTILE_VERSION=1.0.0 KEYSTILE_INSTALL_DIR=locked install 2>&1 | tail -1
  keystile install: cannot write to locked; choose another with KEYSTILE_INSTALL_DIR
