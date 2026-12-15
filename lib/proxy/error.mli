(** Errors that keystile itself returns to the agent: JSON, with an
    [X-Keystile-Error] header that carries the code. *)

type t =
  | Proxy_auth_required  (** 407 *)
  | Host_not_allowed  (** 403: no service matches, and the policy is deny. *)
  | Service_disabled  (** 403 *)
  | Ambiguous_service  (** 403 *)
  | Forbidden_address  (** 403: the host resolves to a refused address. *)
  | Bad_request  (** 400 *)
  | Placeholder_not_allowed
      (** 400: a placeholder where the service does not replace it. *)
  | Body_too_large  (** 413 *)
  | Credential_error  (** 500: a credential could not be opened or used. *)
  | Credential_refresh_failed
      (** 502: the access token of an OAuth credential could not be refreshed
          (see {!Refresh}). *)
  | Upstream_error  (** 502 *)
  | Upstream_timeout  (** 504: no response headers in time *)
  | Too_many_connections
      (** 429: the session has as many connections open as it may. *)
  | Internal_error  (** 500: anything else that keystile cannot do. *)

val code : t -> string
val status : t -> int

val body :
  ?proposals_url:string ->
  t ->
  message:string ->
  host:string option ->
  vault:string option ->
  string
(** [{"error": code, "message": ..., "host": ..., "vault": ..., "proposals_url":
     ...}], without the keys that are [None]. *)
