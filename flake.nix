{
  description = "Credential-brokering proxy for AI agents";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        # nixpkgs no longer builds for x86_64-darwin (since 26.11).
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      # nixpkgs has caqti 2.3 and Dream 1.0.0~alpha8; keystile needs caqti 3
      # and Dream 1.0. Remove these overrides once nixpkgs has them.
      overlay = final: prev: {
        ocamlPackages = prev.ocamlPackages.overrideScope (
          ofinal: oprev: {
            caqti = oprev.caqti.overrideAttrs (old: {
              version = "3.1.0";
              src = final.fetchurl {
                url = "https://github.com/paurkedal/ocaml-caqti/releases/download/v3.1.0/caqti-v3.1.0.tbz";
                hash = "sha256-Q8/X1BYnviaUSdHxfElih20rOD0S/owFdODgeqPZUkM=";
              };
              propagatedBuildInputs = old.propagatedBuildInputs ++ [ ofinal.x509 ];
            });
            # nixpkgs has Dream 1.0.0~alpha8. dream-httpaf takes its version
            # and source from dream-pure.
            dream-pure = oprev.dream-pure.overrideAttrs (old: {
              version = "1.0.0";
              src = final.fetchurl {
                url = "https://github.com/aantron/dream/releases/download/1.0.0/dream-1.0.0.tbz";
                hash = "sha256-vrNn6aviUJfGxDxGbm7ZrDJJI9sKzczazoNl9SEPhW4=";
              };
              propagatedBuildInputs = old.propagatedBuildInputs ++ [ ofinal.bigstringaf ];
            });
            dream = oprev.dream.overrideAttrs (old: {
              # The httpun patch of nixpkgs is part of 1.0.0.
              patches = [ ];
              # 1.0.0 uses mirage-ptime and mirage-crypto-rng.unix instead.
              propagatedBuildInputs =
                builtins.filter (
                  p:
                  !(builtins.elem (p.pname or "") [
                    "mirage-crypto-rng-lwt"
                    "mirage-clock"
                  ])
                ) old.propagatedBuildInputs
                ++ (with ofinal; [
                  fmt
                  logs
                  graphql_parser
                  mirage-crypto
                  mirage-ptime
                  ptime
                  gluten
                  gluten-lwt-unix
                  h2
                  httpun
                ]);
            });
          }
        );
      };
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ overlay ];
            }
          )
        );
      # The version is the one in lib/keystile.ml, which keystile --version
      # prints.
      version = builtins.head (
        builtins.match ''.*let version = "([^"]+)".*'' (builtins.readFile ./lib/keystile.ml)
      );
      # keystile, built with the OCaml packages of [pkgs].
      keystileFor =
        pkgs:
        pkgs.ocamlPackages.buildDunePackage {
          pname = "keystile";
          inherit version;
          src = ./.;
          propagatedBuildInputs = with pkgs.ocamlPackages; [
            mirage-crypto
            mirage-crypto-rng
            kdf
            digestif
            caqti
            caqti-lwt
            caqti-driver-sqlite3
            caqti-driver-postgresql
            lwt
            yojson
            ptime
            uri
            x509
            mirage-crypto-ec
            mirage-crypto-pk
            fmt
            domain-name
            ipaddr
            cohttp
            cohttp-lwt-unix
            http
            tls
            tls-lwt
            ca-certs
            base64
            logs
            cmdliner
            dream
          ];
          doCheck = true;
          # The proxy tests listen on 127.0.0.1.
          __darwinAllowLocalNetworking = true;
          checkInputs = with pkgs.ocamlPackages; [
            alcotest
            alcotest-lwt
            fmt
            qcheck-core
            qcheck-alcotest
          ];
          nativeCheckInputs = [ pkgs.ocamlformat_0_29_0 ];
          checkPhase = ''
            runHook preCheck
            dune build --root . --profile release @fmt -j $NIX_BUILD_CORES
            # The dev profile makes warnings errors.
            dune build --root . --profile dev @install @runtest -j $NIX_BUILD_CORES
            runHook postCheck
          '';
        };
      # The C libraries that [staticFor] links statically, built with their
      # static libraries.
      staticLibsFor = pkgs: {
        openssl = pkgs.openssl.override { static = true; };
        gmp = pkgs.gmp.overrideAttrs { dontDisableStatic = true; };
        libev = pkgs.libev.overrideAttrs { dontDisableStatic = true; };
        # libpq without Kerberos and curl (OAuth), which the release does not
        # need and which would link more libraries.
        libpq =
          (pkgs.libpq.override {
            gssSupport = false;
            curlSupport = false;
          }).overrideAttrs
            { dontDisableStatic = true; };
        inherit (pkgs) sqlite;
      };
      # keystile with OpenSSL, GMP, SQLite, libpq and libev linked statically,
      # to run without Nix: on macOS it needs only the system's libraries, on
      # Linux (built with musl) nothing. For the release archives and the
      # container image; see docs/release.md and ADR 020.
      staticFor =
        pkgs:
        let
          inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;
          inherit (staticLibsFor pkgs)
            openssl
            gmp
            libev
            libpq
            sqlite
            ;
          # Only the static libraries: the linker takes a .dylib or .so over
          # a .a in the same directory, so this one is searched first.
          libs = pkgs.runCommand "keystile-static-libs" { } (
            ''
              mkdir -p $out/lib
              cp ${openssl.out}/lib/libssl.a ${openssl.out}/lib/libcrypto.a \
                ${gmp.out}/lib/libgmp.a ${libev}/lib/libev.a \
                ${sqlite.out}/lib/libsqlite3.a \
                ${libpq.dev}/lib/libpgcommon.a ${libpq.dev}/lib/libpgport.a \
                $out/lib/
            ''
            # libpq.a needs libpgcommon.a, libpgport.a and OpenSSL. The macOS
            # linker finds them in any order; for GNU ld, libpq.a is a linker
            # script that takes them as one group.
            + (
              if isLinux then
                ''
                  cp ${libpq.dev}/lib/libpq.a $out/lib/libpq-real.a
                  echo "GROUP ($out/lib/libpq-real.a $out/lib/libpgcommon.a $out/lib/libpgport.a $out/lib/libssl.a $out/lib/libcrypto.a)" > $out/lib/libpq.a
                ''
              else
                ''
                  cp ${libpq.dev}/lib/libpq.a $out/lib/
                ''
            )
          );
          flags = [
            "-ccopt"
            "-L${libs}/lib"
          ]
          ++ pkgs.lib.optionals isDarwin [
            "-cclib"
            "-lpgcommon"
            "-cclib"
            "-lpgport"
          ]
          ++ pkgs.lib.optionals isLinux [
            "-ccopt"
            "-static"
          ];
        in
        (keystileFor pkgs).overrideAttrs (old: {
          # The tests run in the default package.
          doCheck = false;
          # Link flags for the executable, without changing bin/dune.
          postPatch = (old.postPatch or "") + ''
            echo '(env (_ (link_flags (:standard ${toString flags}))))' > dune
          '';
          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck
            test "$($out/bin/keystile --version)" = ${version}
          ''
          + pkgs.lib.optionalString isDarwin ''
            # Only libraries that come with macOS.
            if ${pkgs.stdenv.cc.bintools.bintools}/bin/otool -L $out/bin/keystile \
              | tail -n +2 | grep -Ev '^[[:space:]]+(/usr/lib|/System)/'; then
              echo "keystile links a library that macOS does not have" >&2
              exit 1
            fi
          ''
          + pkgs.lib.optionalString isLinux ''
            # No dynamic loader, no shared libraries.
            if ${pkgs.stdenv.cc.bintools.bintools}/bin/readelf -l $out/bin/keystile | grep -q INTERP; then
              echo "keystile is not linked statically" >&2
              exit 1
            fi
          ''
          + ''
            runHook postInstallCheck
          '';
        });
      # THIRD_PARTY_LICENSES of [staticFor pkgs]: the name, version and
      # license of each library linked into keystile (the C libraries, musl
      # on Linux, the OCaml runtime and every OCaml library that keystile
      # depends on) and of htmx, with the license files of its source.
      # meta.license only names a license, so the text comes from the source.
      licensesFor =
        pkgs:
        let
          inherit (pkgs) lib;
          c = staticLibsFor pkgs;
          cLibs = [
            c.openssl
            c.gmp
            c.libpq
            c.libev
            c.sqlite
          ]
          ++ lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.stdenv.cc.libc;
          deps = p: builtins.filter lib.isDerivation (p.propagatedBuildInputs or [ ]);
          node = p: {
            key = p.name;
            inherit p;
          };
          ocamlLibs = map (x: x.p) (
            builtins.genericClosure {
              startSet = map node (deps (keystileFor pkgs));
              operator = x: map node (deps x.p);
            }
          );
          srcOf = p: builtins.unsafeDiscardStringContext (toString p.src);
          cSrcs = map srcOf cLibs;
          # Without the prefix of OCaml libraries that have no pname.
          nameOf = p: lib.removePrefix "ocaml${pkgs.ocamlPackages.ocaml.version}-" (p.pname or p.name);
          # seq on OCaml 4.07 and later is only a name for the standard
          # library's Seq: its source is a file in nixpkgs.
          stub = p: lib.hasPrefix "${nixpkgs}/" (srcOf p);
          # Licenses that a source gives only in the first comment of a file,
          # not in a license file: bstr's C stubs are under ISC.
          licenseComments = {
            bstr = [ "lib/bstr.c" ];
          };
          # A package's licenses as SPDX expressions: nixpkgs lists the OCaml
          # linking exception as a license of its own.
          spdxOf =
            l:
            if l ? licenses then
              "(${lib.concatMapStringsSep " ${l.operator} " spdxOf l.licenses})"
            else
              l.spdxId or "LicenseRef-${l.shortName or "unknown"}";
          licensesOf =
            p:
            let
              all = map spdxOf (lib.toList (p.meta.license or [ ]));
              exception = "OCaml-LGPL-linking-exception";
              withException = builtins.elem exception all;
            in
            map (l: if withException then "${l} WITH ${exception}" else l) (lib.remove exception all);
          licenseOf = p: lib.concatStringsSep ", " (licensesOf p);
          section = names: p: ''
            section ${
              lib.escapeShellArgs (
                [
                  names
                  (p.version or "")
                  (licenseOf p)
                  p.src
                ]
                ++ licenseComments.${nameOf p} or [ ]
              )
            }
          '';
          # Libraries from one source, such as tls and tls-lwt, share a
          # section; those of the C libraries' sources (zarith's GMP, for
          # one) are left to the C libraries'.
          ocamlSections = lib.sort (a: b: a.names < b.names) (
            lib.mapAttrsToList (_: ps: {
              names = lib.concatStringsSep ", " (lib.sort (a: b: a < b) (map nameOf ps));
              p = builtins.head ps;
            }) (lib.groupBy srcOf (builtins.filter (p: !(builtins.elem (srcOf p) cSrcs || stub p)) ocamlLibs))
          );
          # The version in the name of lib/web/assets/htmx-<version>.min.js.
          htmxVersion = lib.pipe (builtins.readDir ./lib/web/assets) [
            builtins.attrNames
            (builtins.filter (f: lib.hasPrefix "htmx-" f && lib.hasSuffix ".min.js" f))
            builtins.head
            (lib.removePrefix "htmx-")
            (lib.removeSuffix ".min.js")
          ];
          gmpUrl = lib.replaceStrings [ "mirror://gnu/" ] [ "https://ftpmirror.gnu.org/" ] (
            builtins.head c.gmp.src.urls
          );
        in
        pkgs.runCommand "keystile-third-party-licenses-${version}"
          {
            nativeBuildInputs = [ pkgs.unzip ];
          }
          ''
            n=0
            section() {
              n=$((n + 1))
              names=$1 version=$2 license=$3 src=$4
              shift 4
              mkdir "src$n"
              (cd "src$n" && unpackFile "$src") >&2
              {
                printf '%s\n' "================================================================================"
                printf '%s %s\nLicense: %s\n' "$names" "$version" "$license"
              } >> $out
              found=
              while IFS= read -r -d "" file; do
                printf '\n--- %s\n\n' "''${file#src$n/*/}" >> $out
                cat "$file" >> $out
                found=1
              # At the top of the source, or in a directory licenses there.
              done < <(find "src$n" -maxdepth 3 -type f \( -name 'LICENSE*' \
                -o -name 'LICENCE*' -o -name 'COPYING*' -o -name 'COPYRIGHT*' \) \
                \( -path "src$n/*/*/*" -ipath "src$n/*/licenses/*" -o ! -path "src$n/*/*/*" \) \
                -print0 | LC_ALL=C sort -z)
              for file in "$@"; do
                printf '\n--- %s (its first comment)\n\n' "$file" >> $out
                sed -n '1,/\*\//p' "src$n"/*/"$file" >> $out
              done
              if [ -z "$found" ]; then
                echo "no license file in the source of $names" >&2
                exit 1
              fi
              printf '\n' >> $out
            }
            cat > $out <<'EOF'
            keystile ${version}: third-party licenses

            keystile is licensed under the MIT License (LICENSE). The keystile
            binary also contains the libraries below, linked statically, and
            htmx. Each section gives a library's name, version and license,
            then the license files of its source.

            GMP ${c.gmp.version} is licensed under the GNU LGPL v3 or later
            (or the GNU GPL v2 or later), and it is linked statically. To
            relink keystile with a modified GMP, take keystile's source for
            this version, https://github.com/getkeystile/keystile/tree/v${version},
            change `gmp` in `staticLibsFor` in its flake.nix, and build with
            `nix build .#static`; flake.lock pins every other input. GMP's
            source is ${gmpUrl}
            (${c.gmp.src.outputHash}),
            with the patches of the nixpkgs that flake.lock pins.

            EOF
            printf '%s\nC libraries\n%s\n\n' "################################################################################" "################################################################################" >> $out
            ${lib.concatMapStrings (p: section (if p == c.gmp then "gmp" else nameOf p) p) cLibs}
            printf '%s\nOCaml\n%s\n\n' "################################################################################" "################################################################################" >> $out
            ${section "OCaml runtime" pkgs.ocamlPackages.ocaml}
            ${lib.concatMapStrings (g: section g.names g.p) ocamlSections}
            printf '%s\nhtmx ${htmxVersion} (lib/web/assets)\nLicense: 0BSD\n\n' "================================================================================" >> $out
            cat ${./lib/web/assets/htmx-LICENSE} >> $out
          '';
      # The release archive of [static]: keystile_<version>_<os>_<arch>.tar.gz,
      # the names that Homebrew, mise and aqua expect, with the license, the
      # third-party licenses and the README.
      archiveFor =
        pkgs: static: licenses:
        let
          platform = pkgs.stdenv.hostPlatform;
          os = if platform.isDarwin then "darwin" else "linux";
          arch = if platform.isAarch64 then "arm64" else "amd64";
          name = "keystile_${version}_${os}_${arch}.tar.gz";
        in
        pkgs.runCommand name { nativeBuildInputs = [ pkgs.gnutar ]; } ''
          mkdir files $out
          cp ${static}/bin/keystile files/keystile
          cp ${./LICENSE} files/LICENSE
          cp ${licenses} files/THIRD_PARTY_LICENSES
          cp ${./README.md} files/README.md
          chmod 755 files/keystile
          chmod 644 files/LICENSE files/THIRD_PARTY_LICENSES files/README.md
          tar --sort=name --owner=0 --group=0 --numeric-owner \
            --mtime=@${toString self.lastModified} --format=gnu \
            -C files -cf - keystile LICENSE THIRD_PARTY_LICENSES README.md \
            | gzip -9n > $out/${name}
        '';
    in
    {
      packages = forAllSystems (
        pkgs:
        let
          # On Linux, with musl, so that it links statically. Little of musl
          # is in cache.nixos.org, so the OCaml libraries take what keystile
          # links anyway rather than more to build: the libpq of
          # [staticLibsFor] (not one with curl and Kerberos), and for
          # ca-certs' tests the CA certificates of glibc (not musl's, which
          # need Python to build). musl's SQLite is built here too, and one
          # of its tests (notify2.test, of threads waiting on each other's
          # locks) fails now and then on a busy runner; the tests do not
          # change what it builds.
          staticPkgs =
            if pkgs.stdenv.hostPlatform.isLinux then
              pkgs.pkgsMusl.appendOverlays [
                (final: prev: {
                  sqlite = prev.sqlite.overrideAttrs { doCheck = false; };
                  ocamlPackages = prev.ocamlPackages.overrideScope (
                    ofinal: oprev: {
                      postgresql = oprev.postgresql.override { inherit (staticLibsFor final) libpq; };
                      ca-certs = oprev.ca-certs.override { inherit (pkgs) cacert; };
                    }
                  );
                })
              ]
            else
              pkgs;
          inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) static licenses;
        in
        {
          default = keystileFor pkgs;
          static = staticFor staticPkgs;
          licenses = licensesFor staticPkgs;
          archive = archiveFor pkgs static licenses;
        }
        # The container image, for Linux: the static keystile, the CA
        # certificates and the licenses, run as an unprivileged user with its
        # data in /data. See site/src/content/docs/deploy/containers.md
        # and ADR 032.
        // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          container =
            let
              # The binary alone: [static] keeps its OCaml libraries as
              # dependencies, and the binary names OpenSSL's directory of
              # configuration, which is not in the image (nor, for the
              # archives, outside Nix).
              keystile =
                pkgs.runCommand "keystile-${version}-bin"
                  {
                    nativeBuildInputs = [ pkgs.removeReferencesTo ];
                    allowedReferences = [ ];
                  }
                  ''
                    install -Dm755 ${static}/bin/keystile $out/bin/keystile
                    remove-references-to -t ${(staticLibsFor staticPkgs).openssl.etc} $out/bin/keystile
                  '';
              # The CA certificates trusted for TLS servers. ca-bundle.crt
              # also holds OpenSSL's TRUSTED CERTIFICATE blocks: the same
              # roots with their trust rules, and the roots for e-mail only.
              # x509 cannot read them, and ca-certs warned "Ignored N trust
              # anchors" at every start, so only the plain certificates go in.
              caBundle = pkgs.runCommand "keystile-ca-bundle-${pkgs.cacert.version}" { } ''
                mkdir -p $out/etc/ssl/certs
                awk '/^-----BEGIN CERTIFICATE-----$/ { p = 1 } p { print } /^-----END CERTIFICATE-----$/ { p = 0 }' \
                  ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt > $out/etc/ssl/certs/ca-bundle.crt
                n=$(grep -c '^-----BEGIN CERTIFICATE-----$' $out/etc/ssl/certs/ca-bundle.crt)
                if [ "$n" -lt 100 ] || grep -q TRUSTED $out/etc/ssl/certs/ca-bundle.crt; then
                  echo "the CA bundle has $n certificates" >&2
                  exit 1
                fi
              '';
              # The CA certificates come from NSS's certdata.txt, which has
              # no license file of its own: NSS's COPYING holds the MPL 2.0.
              docs = pkgs.runCommand "keystile-${version}-licenses" { } ''
                doc=$out/usr/share/doc/keystile
                install -Dm644 ${./LICENSE} $doc/LICENSE
                install -Dm644 ${licenses} $doc/THIRD_PARTY_LICENSES
                cat > $doc/CA_CERTIFICATES <<'EOF'
                /etc/ssl/certs/ca-bundle.crt, the CA certificates trusted for TLS
                servers, is made from certdata.txt of Mozilla NSS
                ${pkgs.cacert.version}, licensed under the Mozilla Public License 2.0
                (MPL-2.0). Its source is
                ${builtins.head pkgs.cacert.src.urls}.
                The license below is NSS's COPYING, from the source of NSS
                ${pkgs.nss.version}: ${builtins.head pkgs.nss.src.urls}.

                EOF
                cat ${pkgs.nss.src}/COPYING >> $doc/CA_CERTIFICATES
              '';
              # keystile's own license only: the third parties' are in
              # THIRD_PARTY_LICENSES in the image. GHCR takes the licenses
              # label up to 256 characters (its documentation, "Labelling
              # container images"), and the assert keeps every label in it.
              labels = {
                "org.opencontainers.image.source" = "https://github.com/getkeystile/keystile";
                "org.opencontainers.image.licenses" = "MIT";
                "org.opencontainers.image.version" = version;
              };
            in
            assert pkgs.lib.assertMsg (pkgs.lib.all (l: builtins.stringLength l <= 256) (
              builtins.attrValues labels
            )) "a label of the image is longer than GHCR's 256 characters";
            pkgs.dockerTools.buildLayeredImage {
              name = "keystile";
              tag = version;
              contents = [
                caBundle
                docs
              ];
              fakeRootCommands = ''
                mkdir -p data tmp
                chown 65532:65532 data
                chmod 1777 tmp
              '';
              config = {
                Entrypoint = [ "${keystile}/bin/keystile" ];
                Cmd = [
                  "server"
                  "--listen"
                  "0.0.0.0:14321"
                  "--proxy-listen"
                  "0.0.0.0:14322"
                ];
                User = "65532:65532";
                Env = [
                  "KEYSTILE_DATA_DIR=/data"
                  "SSL_CERT_FILE=${caBundle}/etc/ssl/certs/ca-bundle.crt"
                ];
                ExposedPorts = {
                  "14321/tcp" = { };
                  "14322/tcp" = { };
                };
                Volumes."/data" = { };
                Labels = labels;
              };
            };
        }
      );

      checks = forAllSystems (pkgs: {
        keystile = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        # The tests again, with the stores of the store, Web API, proxy and CA
        # tests on PostgreSQL (test/test_db): a server on a Unix socket in
        # the build directory.
        postgres =
          let
            # nixpkgs marks the hook bad on darwin, for PostgreSQL's own
            # tests; it starts a server for keystile's tests there too.
            postgresqlTestHook = pkgs.postgresqlTestHook.overrideAttrs (old: {
              meta = old.meta // {
                badPlatforms = [ ];
              };
            });
          in
          self.packages.${pkgs.stdenv.hostPlatform.system}.default.overrideAttrs (old: {
            pname = "keystile-postgres-tests";
            nativeCheckInputs = old.nativeCheckInputs ++ [
              pkgs.postgresql
              postgresqlTestHook
            ];
            # A database unlike the defaults that keystile relies on: an ICU
            # collation, which folds and orders beyond ASCII, and REPEATABLE
            # READ, which keystile's transactions must override.
            postgresqlTestSetupSQL = ''
              CREATE ROLE test_user LOGIN;
              CREATE DATABASE test_db OWNER test_user TEMPLATE template0
                LOCALE_PROVIDER icu ICU_LOCALE 'en-US';
              ALTER DATABASE test_db
                SET default_transaction_isolation = 'repeatable read';
            '';
            postgresqlTestSetupPost = ''
              export KEYSTILE_TEST_DATABASE_URL="postgresql:///$PGDATABASE?host=$PGHOST&user=$PGUSER"
            '';
            # Only the tests matter: no dev, doc or man outputs either.
            outputs = [ "out" ];
            installPhase = "touch $out";
            dontFixup = true;
          });
      });

      devShells = forAllSystems (
        pkgs:
        let
          keystile = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        in
        {
          default = pkgs.mkShell {
            inputsFrom = [ keystile ];
            packages = [
              pkgs.ocamlPackages.ocaml-lsp
              # Keep in sync with the version in .ocamlformat.
              pkgs.ocamlformat_0_29_0
              # To measure the coverage of the tests (CONTRIBUTING.md).
              pkgs.ocamlPackages.bisect_ppx
              # For terraform-provider-keystile.
              pkgs.go
              pkgs.gopls
              # For the TLA+ specification in spec/.
              pkgs.tlaplus
              # To run the tests on PostgreSQL (README.md, Development).
              pkgs.postgresql
              # For the website in site/ (Astro and Starlight).
              pkgs.nodejs
            ];
          };

          # Smaller shells for CI, so that each job fetches only what it uses.
          ocaml = pkgs.mkShell { inputsFrom = [ keystile ]; };
          # bisect_ppx from nixpkgs, not opam: see ADR 038.
          coverage = pkgs.mkShell {
            inputsFrom = [ keystile ];
            packages = [ pkgs.ocamlPackages.bisect_ppx ];
          };
          go = pkgs.mkShell { packages = [ pkgs.go ]; };
          # The provider's acceptance tests, with OpenTofu (Terraform is unfree).
          tfacc = pkgs.mkShell {
            packages = [
              pkgs.go
              pkgs.opentofu
            ];
          };
          tla = pkgs.mkShell { packages = [ pkgs.tlaplus ]; };
          # The website in site/, with the same Node as the default shell.
          site = pkgs.mkShell { packages = [ pkgs.nodejs ]; };
        }
      );

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
