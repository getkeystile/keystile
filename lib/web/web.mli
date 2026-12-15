(** The Web API and the Web UI on one listener. *)

val handler : Api.t -> Dream.handler
(** A route that does not exist gives a JSON error under [/api/] and Dream's 404
    elsewhere. Every response refuses to be framed. *)
