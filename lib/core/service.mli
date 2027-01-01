(** Services: which requests a vault handles, and how it authenticates them. *)

type rule = private {
  host : Host_pattern.t;
  port : int option;  (** [None] matches any port. *)
  path_prefix : string option;  (** Normalized, see {!Path}. *)
}

type t = private {
  name : string;
  rule : rule;
  auth : Auth.t;
  substitutions : Substitution.t list;
  substitution_headers : string list;
      (** The headers whose values substitutions may change, compared
          case-insensitively. Empty: none. *)
  substitution_query_params : string list;
      (** The query parameters whose values substitutions may change, compared
          as sent. Empty: none. *)
  enabled : bool;
}

val make :
  name:string ->
  host:string ->
  ?port:int ->
  ?path_prefix:string ->
  auth:Auth.t ->
  ?substitutions:Substitution.t list ->
  ?substitution_headers:string list ->
  ?substitution_query_params:string list ->
  ?enabled:bool ->
  unit ->
  (t, string) result
(** Validates the name, the host pattern, the port, the path prefix, the auth
    and the names for substitutions (header names are tokens, listed once
    whatever their case; query parameter names have no [&;=#%+?], space or
    control characters), and refuses two substitutions with the same
    placeholder. *)

val of_stored :
  name:string ->
  host:string ->
  ?port:int ->
  ?path_prefix:string ->
  auth:Auth.t ->
  ?substitutions:Substitution.t list ->
  ?substitution_headers:string list ->
  ?substitution_query_params:string list ->
  ?enabled:bool ->
  unit ->
  (t, string) result
(** A service read back from the store, which {!make} checked when it was
    written. It parses the host pattern and checks nothing again. The path
    prefix is normalized with {!Path.normalize}, as requests are, so that one
    that an older version stored unnormalized matches as it did; one that is not
    well formed stays as it is, and a request it would match is refused. A
    stricter check in a later version must not make a stored service unreadable;
    [keystile doctor] reports a stored path prefix that {!make} would now refuse
    or write otherwise. *)

val keys : t -> string list
(** Every credential key that the service uses. *)

val same_rule : t -> t -> bool
(** Two services of a vault with the same rule cannot both exist. *)

type scheme = Http | Https

type request = { scheme : scheme; host : string; port : int; path : string }
(** [host] normalized with {!Host_pattern.normalize_host}, [path] with
    {!Path.normalize}, without the query. *)

val matches : t -> request -> bool

val matches_host : t -> scheme:scheme -> host:string -> port:int -> bool
(** A service without a port, or with port 443, matches HTTPS on port 443 only.
    One with another port matches that port, in HTTP or HTTPS. *)

val same_port : t -> t -> bool
(** Whether both match the same ports and schemes: 443 is the same as none. *)

val compare_specificity : t -> t -> int
(** Positive when the first is more specific: an exact host before a wildcard, a
    set port before any port, then the longer path prefix. *)

val matches_decoded : t -> request -> bool
(** {!matches}, with the path prefix read by {!Path.decoded}. *)

val with_slashes : t -> t
(** The service with its path prefix read by {!Path.decoded} and
    {!Path.with_slashes}, only to compare it. *)

val compare_decoded : t -> t -> int
(** {!compare_specificity} of the two services {!with_slashes}. *)
