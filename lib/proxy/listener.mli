(** Listening sockets, and accepting with a limit on open connections. Used by
    the proxy and by the Web API and UI. *)

val src : Logs.src
(** Warnings about full listeners and failing [accept]s. *)

val listen : Lwt_unix.sockaddr -> Lwt_unix.file_descr Lwt.t
(** A listening socket. *)

val accept_loop :
  name:string ->
  max_connections:int ->
  Lwt_unix.file_descr ->
  (Lwt_unix.file_descr -> Lwt_unix.sockaddr -> unit Lwt.t) ->
  unit Lwt.t
(** Accepts connections and runs the handler on each, forever, with at most
    [max_connections] open at once: the next one waits in the listen queue until
    one closes. The handler closes the connection; its exceptions are logged at
    debug level. When the listener is full, or [accept] fails (out of file
    descriptors, say), a warning is logged the first time, then at most once a
    minute while it goes on. *)
