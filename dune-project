(lang dune 3.0)

(name keystile)

(generate_opam_files true)

(source
 (github getkeystile/keystile))

(license MIT)

(authors "Yoshiki Hidaka <y.hidaka.kobe@gmail.com>")

(maintainers "Yoshiki Hidaka <y.hidaka.kobe@gmail.com>")

(package
 (name keystile)
 (synopsis "Credential-brokering proxy for AI agents")
 (description
  "keystile keeps credentials away from AI agents. Agents send their HTTP traffic through keystile's proxy with a short-lived session token, and keystile adds the credentials that match the destination host before forwarding the request.")
 (tags
  (proxy secrets agents))
 (depends
  (ocaml
   (>= 5.4))
  (mirage-crypto
   (>= 2.0))
  (mirage-crypto-rng
   (>= 2.0))
  conf-libssl
  (digestif
   (>= 1.2))
  (yojson
   (>= 2.0))
  (caqti
   (>= 3.0))
  (caqti-lwt
   (>= 3.0))
  (caqti-driver-sqlite3
   (>= 3.0))
  (caqti-driver-postgresql
   (>= 3.0))
  (postgresql
   (>= 5.0))
  (lwt
   (>= 5.6))
  (ptime
   (>= 1.0))
  (uri
   (>= 4.0))
  (x509
   (>= 1.2))
  (mirage-crypto-ec
   (>= 2.0))
  (mirage-crypto-pk
   (>= 2.0))
  (fmt
   (>= 0.9))
  (domain-name
   (>= 0.4))
  (ipaddr
   (>= 5.0))
  (cohttp
   (>= 6.0))
  (cohttp-lwt-unix
   (>= 6.0))
  (http
   (>= 6.0))
  (tls
   (>= 2.0))
  (tls-lwt
   (>= 2.0))
  (ca-certs
   (>= 1.0))
  (base64
   (>= 3.5))
  (logs
   (>= 0.7))
  (cmdliner
   (>= 1.3))
  (dream
   (>= 1.0.0))
  (alcotest
   (and
    :with-test
    (>= 1.7)))
  (kdf
   (and
    :with-test
    (>= 1.1)))
  (alcotest-lwt
   (and
    :with-test
    (>= 1.7)))
  (qcheck-core
   (and
    :with-test
    (>= 0.91)))
  (qcheck-alcotest
   (and
    :with-test
    (>= 0.91)))))
