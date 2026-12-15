keystile run takes a run token only. An API token can do anything, and the
command that keystile run starts could read it, so it is refused before
anything is sent.

  $ export KEYSTILE_ENDPOINT=http://127.0.0.1:9
  $ unset KEYSTILE_TOKEN
  $ keystile run --agent bot --vault main -- true
  keystile: KEYSTILE_TOKEN must hold a run token (ks_run_...); create one on the agent's page, or with keystile run-token create
  [125]

  $ KEYSTILE_TOKEN=ks_api_secret keystile run --agent bot --vault main -- true
  keystile: KEYSTILE_TOKEN holds an API token, which can do anything and which the command could read; give keystile run a run token (ks_run_...) instead: keystile run-token create
  [125]

  $ KEYSTILE_TOKEN=ks_sess_secret keystile run --agent bot --vault main -- true
  keystile: KEYSTILE_TOKEN must hold a run token (ks_run_...); create one on the agent's page, or with keystile run-token create
  [125]

A run token goes on to the Web API.

  $ KEYSTILE_TOKEN=ks_run_secret keystile run --agent bot --vault main -- true 2>&1 | grep -o 'cannot reach [^:]*:[^:]*:[0-9]*'
  cannot reach http://127.0.0.1:9

keystile run-token needs an API token.

  $ KEYSTILE_TOKEN=ks_run_secret keystile run-token list
  keystile: KEYSTILE_TOKEN must hold an API token (ks_api_...); create an API token on your account page of the Web UI, or with POST /api/v1/tokens, and give it in KEYSTILE_TOKEN
  [2]

An HTTPS Web API whose host TLS cannot check, neither a name nor an IP
address (a last label of digits only), is refused without connecting. The
user name and password of the endpoint are not shown.

  $ KEYSTILE_TOKEN=ks_run_secret keystile run --endpoint https://user:secret@api.123:9 --agent bot --vault main -- true
  keystile: cannot reach https://api.123:9: api.123 is not a host name that TLS can verify
  [125]
