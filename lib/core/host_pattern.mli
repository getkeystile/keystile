(** Host patterns of services. *)

type t = private
  | Exact of string  (** A host name or an IPv4 address, in lower case. *)
  | Wildcard of string
      (** [*.example.com] is [Wildcard "example.com"]: it matches hosts with
          exactly one more label, such as [a.example.com], but not [example.com]
          or [a.b.example.com]. *)

val of_string : string -> (t, string) result
(** Parses [api.example.com], [*.example.com] or [192.0.2.1]. Names are compared
    in lower case. Names that are not ASCII are refused for now (IDNA comes
    later); so are IPv6 addresses. A wildcard needs at least two labels after
    [*.], so that [*.com] is refused. *)

val to_string : t -> string
val equal : t -> t -> bool

val normalize_host : string -> (string, string) result
(** Validates a host as it appears in a request and puts it in lower case. *)

val matches : t -> string -> bool
(** [matches p host], where [host] was normalized with {!normalize_host}. *)

val is_exact : t -> bool
