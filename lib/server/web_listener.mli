(** The listener of the Web API and UI: Dream's HTTP server, with a limit on
    open connections and on the time a request may take. *)

type limits = {
  max_connections : int;
      (** Connections served at once. Further ones wait in the listen queue
          until one closes. *)
  request_timeout : float;
      (** Seconds within which each request must arrive and be answered, counted
          from when the connection opens or from the previous answer. The
          connection is closed when they run out. *)
}

val default_limits : limits
(** 32 connections, 30 s. *)

val serve : limits -> Lwt_unix.file_descr -> Dream.handler -> unit Lwt.t
(** Accepts connections on a listening socket and serves them, forever. *)

val listen_unix :
  path:string ->
  group:string option ->
  (Lwt_unix.file_descr, string) result Lwt.t
(** A listening Unix socket at [path], with mode 0660 and the group [group], or
    keystile's: its owner and group can connect. keystile must be a member of
    [group]. The directory of [path] must be a directory that only keystile or
    root owns and can write to. A socket left at [path] by a server that stopped
    is replaced; one that answers, or a file that is not a socket, is an error.
*)

val remove_unix : string -> unit
(** Removes the socket file, when the server stops. *)
