With --json, keystile prints one JSON object on standard output, and a line
for people on standard error. The exit code says what kind of error it was:
1 for a failure, 2 for the command line or a missing input.

  $ export KEYSTILE_ENDPOINT=http://127.0.0.1:9
  $ unset KEYSTILE_TOKEN KEYSTILE_MASTER_PASSWORD KEYSTILE_OWNER_PASSWORD

  $ keystile run-token list --json 2>/dev/null
  {"ok":false,"error":{"code":"input_required","message":"KEYSTILE_TOKEN must hold an API token (ks_api_...)","hint":"create an API token on your account page of the Web UI, or with POST /api/v1/tokens, and give it in KEYSTILE_TOKEN"}}
  [2]

  $ KEYSTILE_TOKEN=ks_run_secret keystile run-token revoke rt1 --json 2>/dev/null
  {"ok":false,"error":{"code":"wrong_token_kind","message":"KEYSTILE_TOKEN must hold an API token (ks_api_...)","hint":"create an API token on your account page of the Web UI, or with POST /api/v1/tokens, and give it in KEYSTILE_TOKEN"}}
  [2]

  $ KEYSTILE_TOKEN=ks_api_secret keystile run-token list --json
  {"ok":false,"error":{"code":"unreachable","message":"cannot reach http://127.0.0.1:9: Connection refused"}}
  keystile: cannot reach http://127.0.0.1:9: Connection refused
  [1]

A user name and password in the endpoint stay out of messages.

  $ KEYSTILE_TOKEN=ks_api_secret keystile run-token list --json --endpoint http://me:hunter2@127.0.0.1:9 2>&1 | grep -c hunter2
  0
  [1]

An error on the command line is a usage error.

  $ keystile run-token create --json 2>/dev/null
  {"ok":false,"error":{"code":"usage","message":"required option --name is missing"}}
  [2]

So is an expiry that is not a day or more, or whose seconds would overflow.

  $ for days in 0 -1 1.5 72057594037927937; do
  >   KEYSTILE_TOKEN=ks_api_secret keystile run-token create --json --name n --agent a --vault v --expires-in-days=$days 2>/dev/null
  > done
  {"ok":false,"error":{"code":"usage","message":"option --expires-in-days: invalid value 0, expected a whole number of days, 1 or more"}}
  {"ok":false,"error":{"code":"usage","message":"option --expires-in-days: invalid value -1, expected a whole number of days, 1 or more"}}
  {"ok":false,"error":{"code":"usage","message":"option --expires-in-days: invalid value 1.5, expected a whole number of days, 1 or more"}}
  {"ok":false,"error":{"code":"usage","message":"option --expires-in-days: invalid value 72057594037927937, expected a whole number of days, 1 or more"}}
  [2]

A message that cmdliner wraps onto more lines is whole.

  $ keystile bogus --json 2>/dev/null
  {"ok":false,"error":{"code":"usage","message":"unknown command bogus. Must be one of ca, doctor, init, migrate-db, run, run-token, server or skills"}}
  [2]

An address to allow that is not an IP address or a CIDR block is one too.

  $ keystile server --data-dir data --allow-private-upstream 10.0.0.0/8,db.local
  Usage: keystile server [--help] [OPTION]…
  keystile: option --allow-private-upstream: invalid element in list
            (10.0.0.0/8,db.local): db.local is not an IP address or a CIDR
            block
  [2]

A limit that is not positive is a usage error too.

  $ keystile server --data-dir data --max-sessions-per-agent 0
  keystile: --max-sessions-per-agent must be positive
  [2]

--json never asks for a password: without one, the command fails at once
and says how to give it. So does --no-input, and KEYSTILE_NO_INPUT.

  $ keystile init --json --email owner@example.com --data-dir data 2>/dev/null
  {"ok":false,"error":{"code":"input_required","message":"the master password is needed, and keystile does not ask for it with --no-input or --json","hint":"give it with --master-password-file, --password-stdin or KEYSTILE_MASTER_PASSWORD"}}
  [2]

  $ KEYSTILE_NO_INPUT=1 keystile server --data-dir data
  keystile: the master password is needed, and keystile does not ask for it with --no-input or --json; give it with --master-password-file, --password-stdin or KEYSTILE_MASTER_PASSWORD
  [2]

  $ printf 'master password 1\n' > master
  $ keystile init --json --email owner@example.com --data-dir data --master-password-file master 2>/dev/null
  {"ok":false,"error":{"code":"input_required","message":"the owner password is needed, and keystile does not ask for it with --no-input or --json","hint":"give it with --owner-password-file or KEYSTILE_OWNER_PASSWORD"}}
  [2]

  $ printf 'owner password 1\n' > owner
  $ keystile init --json --email owner@example.com --data-dir data --master-password-file master --owner-password-file owner
  {"ok":true,"data":{"data_dir":"data"}}

  $ keystile ca --json --data-dir data -o ca.pem
  {"ok":true,"data":{"path":"ca.pem"}}

  $ keystile ca --json --data-dir data | grep -c '^{"ok":true,"data":{"pem":"-----BEGIN CERTIFICATE-----'
  1

  $ keystile ca --json --data-dir nowhere
  {"ok":false,"error":{"code":"failed","message":"there is no database in nowhere; run keystile init"}}
  keystile: there is no database in nowhere; run keystile init
  [1]

No message carries the passwords.

  $ keystile init --json --email owner@example.com --data-dir data --master-password-file master --owner-password-file owner 2>&1 | grep -c 'password 1'
  0
  [1]

keystile run: standard output is the command's, so with --json keystile's
own errors go to standard error, and exit with 125. A token is never in them.

  $ KEYSTILE_TOKEN=ks_api_secret keystile run --json -- true 2>&1 >/dev/null
  {"ok":false,"error":{"code":"wrong_token_kind","message":"KEYSTILE_TOKEN holds an API token, which can do anything and which the command could read","hint":"give keystile run a run token (ks_run_...) instead: keystile run-token create"}}
  [125]

  $ KEYSTILE_TOKEN=ks_run_secret keystile run --json -- true 2>&1 >/dev/null
  {"ok":false,"error":{"code":"unreachable","message":"cannot reach http://127.0.0.1:9: Connection refused"}}
  [125]

  $ keystile run --json --bogus -- true 2>/dev/null
  [125]

  $ keystile run --json --bogus -- true 2>&1 >/dev/null | tail -1
  {"ok":false,"error":{"code":"usage","message":"unknown option --bogus"}}

  $ KEYSTILE_TOKEN=ks_run_secret keystile run -- true 2>&1 | grep -c secret
  0
  [1]

An endpoint without a scheme is refused, and not shown: its user name and
password would not be parsed as such.

  $ KEYSTILE_TOKEN=ks_api_secret keystile run-token list --json --endpoint me:hunter2@127.0.0.1:9
  {"ok":false,"error":{"code":"usage","message":"--endpoint is not an http(s) URL"}}
  keystile: --endpoint is not an http(s) URL
  [2]
