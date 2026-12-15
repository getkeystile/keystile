(** Where a request goes: the authority of [CONNECT], or an absolute-form
    request target. *)

type t = { host : string; port : int }
(** [host] is normalized (see {!Keystile_core.Host_pattern.normalize_host}); an
    IPv6 address is kept without brackets. *)

val of_authority : string -> (t, string) result
(** [host:port] or [[ipv6]:port], as in [CONNECT]. The port is required. *)

type absolute = {
  target : t;
  scheme : [ `Http | `Https ];
  path : string;  (** Raw, as sent; [/] when empty. *)
  query : string option;  (** Raw, without [?]. *)
}

val of_absolute : string -> (absolute, string) result
(** [http://host[:port]/path?query]. The port defaults to 80, or 443 for
    [https]. A user and password in the URL are refused. *)

val split_resource : string -> string * string option
(** [/path?query] into the path and the query. *)

val host_header : t -> default_port:int -> string
(** The value of a [Host] header for the target. *)
