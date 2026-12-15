(** One line in the log for each request to the Web API and UI: the method, the
    path without its query, the status and the time it took. Dream's own logger
    writes the query and the [Location] of a redirect, which hold the codes and
    states of the OpenID Connect and OAuth callbacks; this one writes neither.
*)

val src : Logs.src
(** [keystile.web]. *)

val middleware : Dream.middleware
