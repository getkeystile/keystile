(** What the proxy does with a request, given the services of the vault. This is
    the [Request] and [Connect] steps of [spec/Keystile.tla]; the session and
    the grant are checked by the caller. *)

type policy = Deny | Passthrough

val policy_of_string : string -> (policy, string) result
val string_of_policy : policy -> string

type outcome =
  | Use of Service.t  (** Inject the service's credentials. *)
  | Forward_unmatched  (** No service matches; the policy is passthrough. *)
  | Host_not_allowed  (** No service matches; the policy is deny (403). *)
  | Service_disabled of Service.t
      (** The most specific match is disabled (403). It does not fall back to a
          less specific service. *)
  | Invalid_path of string
      (** The path has an empty, [.] or [..] segment (400); see {!Path.check}.
          No service is chosen for it. *)
  | Ambiguous of Service.t list
      (** Several services are equally specific. Saving services prevents this;
          the proxy refuses the request if it happens anyway. *)

val select : Service.t list -> Service.request -> Service.t list
(** The most specific matching services, enabled or not. *)

val decide : policy -> Service.t list -> Service.request -> outcome

val connect_allowed :
  policy -> Service.t list -> host:string -> port:int -> bool
(** Whether to accept [CONNECT host:port]: with the deny policy, only if an
    enabled service matches HTTPS to the host and port, whatever its path
    prefix. *)
