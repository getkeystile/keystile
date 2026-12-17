(** JSON forms of auths, substitutions and services, as the database stores them
    and the Web API exchanges them. See "Services" in
    [site/src/content/docs/how-it-works/services.md]. *)

type t = Yojson.Safe.t

val only : string list -> t -> (unit, string) result
(** [Error "unknown field: <key>"] for the first key of an object that is not in
    the list, [Error "duplicate field: <key>"] for a key that comes twice;
    [Ok ()] for anything else. The [_of_json] readers below refuse such keys
    this way, in nested objects too. *)

val auth_to_json : Auth.t -> t
val auth_of_json : t -> (Auth.t, string) result
val substitutions_to_json : Substitution.t list -> t
val substitutions_of_json : t -> (Substitution.t list, string) result
val names_to_json : string list -> t

val names_of_json : string -> t -> (string list, string) result
(** A list of strings; [null] is the empty list. The first argument names the
    field in errors. *)

val service_to_json : Service.t -> t
(** [{"name", "host", "port", "path_prefix", "auth", "substitutions",
     "substitution_headers", "substitution_query_params", "enabled"}], with
    [null] for a missing port or prefix. *)

val service_fields : string list
(** The keys of {!service_to_json}. *)

val service_of_json :
  ?unnamed:(string -> Substitution.surface -> string) ->
  t ->
  (Service.t, string) result
(** Validates as {!Service.make}, and also refuses a substitution that replaces
    in headers or the query while [substitution_headers] or
    [substitution_query_params] names none: the error is [unnamed key surface]
    ({!unnamed_target_message} by default). {!Service.make} accepts such a
    service, so that rows the store has kept still load. [port], [path_prefix],
    [substitutions], [substitution_headers], [substitution_query_params] and
    [enabled] may be missing. *)

val service_of_stored_json : t -> (Service.t, string) result
(** Reads a service that the store keeps, with {!Service.of_stored}: it checks
    nothing that {!service_of_json} checked when the service was written. *)

val unnamed_target : Service.t -> (string * Substitution.surface) option
(** The key of the first substitution that replaces in headers or the query
    where the service names none, and that surface ([Header] or [Query]). *)

val unnamed_target_message : string -> Substitution.surface -> string
(** The error of {!service_of_json} for {!unnamed_target}: which list to fill
    in. *)
