(** The built-in service catalog, from [catalog/services.json]: services that
    put a static key in a fixed header on a fixed host. A template only fills
    the service form or a request; nothing is created from it by itself. *)

type entry = {
  title : string;
  docs_url : string;  (** The provider's document on authentication. *)
  service : Keystile_core.Service.t;
}

val max_entries : int

val parse : string -> (entry list, string) result
(** The catalog in [s], with every service checked as the Web API checks one,
    and the rules of the catalog: at most [max_entries] entries, unique names,
    an HTTPS [docs_url], an exact host, no port, a credential and no
    substitutions. *)

val all : entry list
(** The catalog of the binary, by name. *)

val find : string -> entry option
val to_json : entry -> Yojson.Safe.t
