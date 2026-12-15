(** Limits on request bodies, before any handler reads one: 1 MiB under [/api/],
    64 KiB for the Web UI's forms. Larger bodies get 413 and the connection is
    closed. A body without [Content-Length] (chunked) is counted while it is
    read. *)

val api_limit : int
val form_limit : int

val middleware : ?limit:int -> Dream.middleware
(** [limit] overrides the limit chosen from the path. *)
