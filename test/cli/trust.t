keystile reads the system's trust store, here SSL_CERT_FILE, for an HTTPS
endpoint. The store can hold a root that x509 warns about, such as
negative-serial.pem, whose serial number is -0x7b (EC-ACC, in some systems'
stores, is one). keystile server read the same store at every start and
showed "[WARNING] negative serial number". Such a warning is not keystile's,
so it is not shown.

  $ export SSL_CERT_FILE=$PWD/negative-serial.pem
  $ unset OCAML_EXTRA_CA_CERTS
  $ KEYSTILE_TOKEN=ks_api_secret keystile run-token list --endpoint https://127.0.0.1:9
  keystile: cannot reach https://127.0.0.1:9: Connection refused
  [1]
