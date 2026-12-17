keystile uses a PostgreSQL database when its URL comes from
--database-url-file or KEYSTILE_DATABASE_URL. The URL's password never shows,
in text or in --json.

  $ unset KEYSTILE_TOKEN KEYSTILE_MASTER_PASSWORD KEYSTILE_DATABASE_URL HTTPS_PROXY https_proxy
  $ ports="--listen 127.0.0.1:0 --proxy-listen 127.0.0.1:0"

Only postgresql:// and postgres:// URLs.

  $ KEYSTILE_DATABASE_URL='mysql://keystile:s3cret-pw@db.example.com/keystile' keystile ca
  keystile: the database URL must start with postgresql:// or postgres://
  [2]

A server that cannot be reached: doctor shows the URL without its password,
and warns that the connection may not use TLS.

  $ printf 'postgresql://keystile:s3cret-pw@127.0.0.1:1/keystile?connect_timeout=2\n' > url
  $ keystile doctor --database-url-file url $ports > out
  [3]
  $ grep -c s3cret out
  0
  [1]
  $ grep -o '^[A-Za-z]* *database *PostgreSQL at postgresql://keystile:\*\*\*@127.0.0.1:1/keystile' out
  FAIL  database         PostgreSQL at postgresql://keystile:***@127.0.0.1:1/keystile
  $ grep -c data_dir out
  0
  [1]

  $ printf 'postgres://keystile@db.example.invalid/keystile?password=s3cret-pw&connect_timeout=2\n' > url
  $ keystile doctor --json --database-url-file url $ports > out
  [3]
  $ grep -c s3cret out
  0
  [1]
  $ grep -o '"id":"database_tls","status":"warn","message":"[^"]*"' out
  "id":"database_tls","status":"warn","message":"sslmode is not set (prefer): the connection to db.example.invalid may not use TLS"

A password in the query, encoded or not, and an sslpassword.

  $ for p in 's3cret%26pw' 's3cret+pw' 's3cret%20pw%23'; do
  >   printf 'postgresql://keystile@127.0.0.1:1/keystile?password=%s&sslpassword=%s-key&connect_timeout=2\n' "$p" "$p" > url
  >   keystile doctor --json --database-url-file url $ports
  > done > out
  [3]
  $ grep -c s3cret out
  0
  [1]

sslmode=require encrypts, but does not check the server's certificate.

  $ printf 'postgresql://keystile@db.example.invalid/keystile?sslmode=require&connect_timeout=2\n' > url
  $ keystile doctor --json --database-url-file url $ports > out
  [3]
  $ grep -o '"id":"database_tls","status":"warn","message":"[^"]*","fix":"[^"]*"' out
  "id":"database_tls","status":"warn","message":"sslmode is require: the connection to db.example.invalid does not check the server's certificate","fix":"add sslmode=verify-full to the database URL"

  $ KEYSTILE_DATABASE_URL='postgresql://keystile:s3cret-pw@127.0.0.1:1/keystile?connect_timeout=2' keystile ca --json > out 2>&1
  [1]
  $ grep -c s3cret out
  0
  [1]

keystile init needs no data directory for PostgreSQL.

  $ printf 'master password 1\n' > master
  $ printf 'owner password 1\n' > owner
  $ KEYSTILE_DATABASE_URL='postgresql://keystile:s3cret-pw@127.0.0.1:1/keystile?connect_timeout=2' keystile init --data-dir data --email owner@example.com --master-password-file master --owner-password-file owner 2>&1 | grep -c s3cret
  0
  [1]
  $ test -e data
  [1]

keystile migrate-db copies the data directory into PostgreSQL, which it
takes from the same places.

  $ keystile migrate-db --data-dir data
  keystile: give the PostgreSQL database to copy to with --database-url-file or KEYSTILE_DATABASE_URL
  [2]
  $ keystile init --data-dir data --email owner@example.com --master-password-file master --owner-password-file owner
  Initialized keystile in data.
  $ printf 'postgresql://keystile:s3cret-pw@127.0.0.1:1/keystile?connect_timeout=2\n' > url
  $ keystile migrate-db --data-dir data --database-url-file url --dry-run --json
  {"ok":true,"data":{"from":"data","to":"postgresql://keystile:***@127.0.0.1:1/keystile?connect_timeout=2","dry_run":true,"tables":{"master_key":1,"ca":1,"settings":0,"users":1,"ui_sessions":0,"api_tokens":0,"user_identities":0,"identity_link_urls":0,"oidc_flows":0,"vaults":0,"vault_members":0,"credentials":0,"oauth_credentials":0,"oauth_connect_flows":0,"services":0,"service_credentials":0,"agents":0,"agent_vaults":0,"run_tokens":0,"agent_tokens":0,"sessions":0,"proposals":0,"request_logs":0,"audit_events":2}}}
  $ keystile migrate-db --data-dir data --database-url-file url > out 2>&1
  [1]
  $ grep -c s3cret out
  0
  [1]
