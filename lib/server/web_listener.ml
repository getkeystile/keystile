open Lwt.Syntax
module Listener = Keystile_proxy.Listener

(* Dream.serve has no limit on open connections and no timeout, and takes no
   accepted sockets. So keystile accepts itself, and passes each connection to
   the handler that Dream.serve would use (plain HTTP, Dream's built-in
   middleware and default error handler). *)
module Http = Dream__http.Http
module Error_handler = Dream__http.Error_handler

type limits = { max_connections : int; request_timeout : float }

let default_limits = { max_connections = 32; request_timeout = 30. }

let close fd =
  if Lwt_unix.state fd <> Lwt_unix.Closed then
    Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit)
  else Lwt.return_unit

(* Whether the client has closed its side: readable, with nothing to read.
   Only peeks, so that httpun still reads what comes. *)
let closed_by_client client =
  let* () = Lwt_unix.wait_read client in
  match
    Unix.recv
      (Lwt_unix.unix_file_descr client)
      (Bytes.create 1) 0 1 [ Unix.MSG_PEEK ]
  with
  | 0 -> Lwt.return_true
  | _ -> Lwt.return_false
  | exception
      Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _) ->
      Lwt.return_false
  | exception Unix.Unix_error _ -> Lwt.return_true

let connection limits handler client addr =
  (* Each request must arrive and be answered within [request_timeout] of the
     connection opening or of the previous answer; otherwise the connection
     is dropped. This covers slow headers, slow bodies and idle connections.
     httpun does not end a connection when the client closes it, so while no
     request is being answered, a client that closes ends it too. *)
  let ended, end_ = Lwt.wait () in
  let finish () = if Lwt.is_sleeping ended then Lwt.wakeup_later end_ () in
  let busy = ref false in
  let timer = ref Lwt.return_unit and watch = ref Lwt.return_unit in
  let idle () =
    Lwt.cancel !timer;
    Lwt.cancel !watch;
    (timer :=
       let+ () = Lwt_unix.sleep limits.request_timeout in
       finish ());
    watch :=
      let+ closed = closed_by_client client in
      if closed && not !busy then finish ()
  in
  let handler req =
    busy := true;
    Lwt.finalize
      (fun () -> handler req)
      (fun () ->
        busy := false;
        idle ();
        Lwt.return_unit)
  in
  idle ();
  let serve =
    Http.(no_tls.create_handler)
      ~certificate_file:"" ~key_file:""
      ~handler:(Http.built_in_middleware Error_handler.default handler)
      ~error_handler:Error_handler.default
  in
  Lwt.finalize
    (fun () ->
      Lwt.catch
        (fun () -> Lwt.pick [ serve addr client; ended ])
        (fun e ->
          Error_handler.tls Error_handler.default addr e;
          Lwt.return_unit))
    (fun () ->
      Lwt.cancel !timer;
      Lwt.cancel !watch;
      close client)

let serve limits fd handler =
  Listener.accept_loop ~name:"web" ~max_connections:limits.max_connections fd
    (connection limits handler)

(* A socket file that no server answers on is left over from one that
   stopped. *)
let stale path =
  match (Unix.lstat path).st_kind with
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Lwt.return (Ok false)
  | Unix.S_SOCK ->
      let fd = Lwt_unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
      Lwt.finalize
        (fun () ->
          Lwt.catch
            (fun () ->
              let+ () = Lwt_unix.connect fd (Unix.ADDR_UNIX path) in
              Error "another server is listening there")
            (function
              | Unix.Unix_error (Unix.ECONNREFUSED, _, _) ->
                  Lwt.return (Ok true)
              | e -> Lwt.fail e))
        (fun () -> close fd)
  | _ -> Lwt.return (Error "the file is not a socket")

let remove_unix path = try Unix.unlink path with Unix.Unix_error _ -> ()

(* Whoever can write to the directory could replace the socket with one of
   their own, so only keystile (and root) may. *)
let check_directory dir =
  match Unix.lstat dir with
  | exception Unix.Unix_error (e, _, _) -> Error (Unix.error_message e)
  | st when st.st_kind <> Unix.S_DIR -> Error "it is not a directory"
  | st when st.st_perm land 0o022 <> 0 ->
      Error "its group or others can write to it"
  | st when st.st_uid <> Unix.geteuid () && st.st_uid <> 0 ->
      Error "it belongs to another user"
  | _ -> Ok ()

let listen_unix ~path ~group =
  let fail e =
    Lwt.return (Error (Printf.sprintf "cannot listen on %s: %s" path e))
  in
  let dir = Filename.dirname path in
  match check_directory dir with
  | Error e -> fail (Printf.sprintf "%s: %s" dir e)
  | Ok () ->
      Lwt.catch
        (fun () ->
          let gid =
            match group with
            | Some g -> (Unix.getgrnam g).Unix.gr_gid
            | None -> Unix.getegid ()
          in
          let* s = stale path in
          match s with
          | Error e -> fail e
          | Ok stale ->
              if stale then Unix.unlink path;
              let fd = Lwt_unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let bound = ref false in
              Lwt.catch
                (fun () ->
                  (* No one but the owner can connect until the mode is
                     set. *)
                  let umask = Unix.umask 0o177 in
                  let* () =
                    Lwt.finalize
                      (fun () ->
                        let+ () = Lwt_unix.bind fd (Unix.ADDR_UNIX path) in
                        bound := true)
                      (fun () ->
                        ignore (Unix.umask umask);
                        Lwt.return_unit)
                  in
                  (* Without a group, the file would take the directory's
                     on some systems. *)
                  Unix.chown path (-1) gid;
                  Unix.chmod path 0o660;
                  Lwt_unix.listen fd 128;
                  Lwt.return (Ok fd))
                (fun e ->
                  let* () = close fd in
                  if !bound then remove_unix path;
                  match (e, group) with
                  | Unix.Unix_error (Unix.EPERM, "chown", _), Some g ->
                      fail
                        (Printf.sprintf "keystile is not a member of group %s" g)
                  | _ -> Lwt.fail e))
        (function
          | Not_found ->
              fail
                (Printf.sprintf "no group %s" (Option.value group ~default:""))
          | Unix.Unix_error (e, _, _) -> fail (Unix.error_message e)
          | e -> Lwt.fail e)
