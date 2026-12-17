keystile doctor checks the server's side, unless it runs under keystile run.
It exits with 3 when a check fails.

  $ unset KEYSTILE_TOKEN KEYSTILE_MASTER_PASSWORD HTTPS_PROXY https_proxy
  $ export KEYSTILE_ENDPOINT=http://127.0.0.1:9
  $ ports="--listen 127.0.0.1:0 --proxy-listen 127.0.0.1:0"

  $ keystile doctor --data-dir data $ports
  FAIL  data_dir         data does not exist
                         fix: keystile init --data-dir data
  ok    listen           the Web API can listen on 127.0.0.1:0
  ok    proxy-listen     the proxy can listen on 127.0.0.1:0
  skip  oidc             no --oidc-issuer
  [3]

  $ printf 'master password 1\n' > master
  $ printf 'owner password 1\n' > owner
  $ keystile init --data-dir data --email owner@example.com --master-password-file master --owner-password-file owner
  Initialized keystile in data.

The master password is checked only when it is given.

  $ keystile doctor --data-dir data $ports
  ok    data_dir         data is private to its owner
  ok    database         schema version 14
  skip  master_password  not given; give it with --master-password-file, --password-stdin or KEYSTILE_MASTER_PASSWORD to check it
  ok    ca               the CA is valid for 3650 more days
  ok    stored_rows      every stored service and pending proposal is valid
  ok    listen           the Web API can listen on 127.0.0.1:0
  ok    proxy-listen     the proxy can listen on 127.0.0.1:0
  skip  oidc             no --oidc-issuer

  $ keystile doctor --json --data-dir data $ports --master-password-file master
  {"ok":true,"data":{"side":"server","failed":0,"warnings":0,"checks":[{"id":"data_dir","status":"pass","message":"data is private to its owner"},{"id":"database","status":"pass","message":"schema version 14"},{"id":"master_password","status":"pass","message":"it opens the data key"},{"id":"ca","status":"pass","message":"the CA is valid for 3650 more days"},{"id":"stored_rows","status":"pass","message":"every stored service and pending proposal is valid"},{"id":"listen","status":"pass","message":"the Web API can listen on 127.0.0.1:0"},{"id":"proxy-listen","status":"pass","message":"the proxy can listen on 127.0.0.1:0"},{"id":"oidc","status":"skip","message":"no --oidc-issuer"}]}}

A wrong master password fails, and is not shown.

  $ KEYSTILE_MASTER_PASSWORD='not the master password' keystile doctor --data-dir data $ports > out
  [3]
  $ grep master_password out
  FAIL  master_password  it does not open the data key: keystile server would stop
  $ grep -c 'not the master' out
  0
  [1]

A data directory that others can read, a proxy that listens beyond loopback,
and a provider over plain HTTP.

  $ chmod 755 data
  $ keystile doctor --data-dir data --listen 127.0.0.1:0 --proxy-listen 0.0.0.0:0 --public-url http://keystile.test --oidc-issuer http://idp.test --oidc-client-id keystile | grep -v '^ok'
  warn  data_dir         data has mode 755: others can read it
                         fix: chmod 700 data
  skip  master_password  not given; give it with --master-password-file, --password-stdin or KEYSTILE_MASTER_PASSWORD to check it
  warn  proxy-exposed    the proxy listens on 0.0.0.0:0 over plain HTTP: keep it on a trusted network
                         fix: https://getkeystile.github.io/keystile/deploy/network/
  FAIL  oidc             --oidc-issuer "http://idp.test" is not HTTPS
                         fix: https://getkeystile.github.io/keystile/deploy/openid-connect/
  $ chmod 700 data

A database that cannot be opened is not fixed by keystile init, which would
refuse an existing one.

  $ cp -R data broken
  $ printf 'not a database' > broken/keystile.db
  $ keystile doctor --data-dir broken $ports | grep -A1 database
  FAIL  database         Request to <sqlite3:broken/keystile.db?write=false&busy_timeout=5000> failed: Sqlite3.prepare: file is not a database. Query: "SELECT version FROM schema_version".
                         fix: check that the user running doctor owns broken and can write it, or restore it: https://getkeystile.github.io/keystile/deploy/backups-and-upgrades/#backups

The agent's side, outside keystile run, and with a session token that the
proxy does not know. The token is never printed.

  $ keystile doctor --agent
  FAIL  environment      HTTPS_PROXY is not set, so traffic does not go through keystile
                         fix: run the agent with keystile run -- <command>
  [3]

  $ HTTPS_PROXY=http://ks_sess_secret@127.0.0.1:9 SSL_CERT_FILE=missing.pem keystile doctor --json > out
  [3]
  $ grep -c secret out
  0
  [1]
  $ grep -o '"id":"[a-z]*","status":"[a-z]*"' out
  "id":"environment","status":"warn"
  "id":"proxy","status":"fail"
  "id":"session","status":"fail"
  "id":"proposals","status":"skip"
  "id":"ca","status":"fail"
  "id":"tls","status":"skip"

With the trust of keystile run, a Web API host that TLS cannot check is
refused too, before any connection.

  $ HTTPS_PROXY=http://ks_sess_secret@127.0.0.1:9 KEYSTILE_ENDPOINT=https://api.123:9 KEYSTILE_ENDPOINT_CA_FILE=missing.pem keystile doctor | grep session
  FAIL  session          cannot reach https://api.123:9: api.123 is not a host name that TLS can verify
  skip  proposals        the session was not checked

The exit codes are listed in the help, without cmdliner's own.

  $ keystile doctor --help=plain | awk '/^EXIT STATUS/ { f = 1; next } /^[A-Z]/ { f = 0 } f && $1 ~ /^[0-9]+$/ { print $1 }'
  0
  1
  2
  3
