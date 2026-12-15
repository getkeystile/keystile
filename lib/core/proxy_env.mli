(** The environment that sends a command's traffic through keystile's proxy:
    what [keystile run] sets and prints with [--print-env], and what the Web UI
    shows when it creates a session. *)

val vars :
  ?no_proxy:string list ->
  proxy_url:string ->
  ca_file:string ->
  unit ->
  (string * string) list
(** The variables, in order: the proxy URL in [HTTPS_PROXY] and the like, the
    hosts that skip the proxy, the path of the CA certificate in [SSL_CERT_FILE]
    and the like, and [NODE_USE_ENV_PROXY=1]. The hosts that skip the proxy are
    the loopback names and addresses, then [no_proxy] without duplicates, an
    IPv6 address without its brackets. *)

val export_lines : (string * string) list -> string list
(** [export NAME=value] for each variable, the value quoted for the shell when
    it holds anything but letters, digits and [@%+=:,./_-]. *)
