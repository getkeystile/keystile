open Lwt.Syntax

let src = Logs.Src.create "keystile.listener" ~doc:"keystile listeners"

module Log = (val Logs.src_log src : Logs.LOG)

let listen addr =
  let fd = Lwt_unix.socket (Unix.domain_of_sockaddr addr) Unix.SOCK_STREAM 0 in
  Lwt_unix.setsockopt fd Unix.SO_REUSEADDR true;
  let* () = Lwt_unix.bind fd addr in
  Lwt_unix.listen fd 128;
  Lwt.return fd

let log_every = 60.

(* A warning that repeats while a condition lasts: logged the first time, then
   at most once every [log_every] seconds, with how often it happened. *)
type repeated = { mutable times : int; mutable logged : float option }

let repeated () = { times = 0; logged = None }

let warn_repeated r f =
  r.times <- r.times + 1;
  let now = Unix.gettimeofday () in
  match r.logged with
  | Some t when now -. t < log_every -> ()
  | _ ->
      r.logged <- Some now;
      let times = r.times in
      r.times <- 0;
      Log.warn (fun m -> f m times)

let accept_loop ~name ~max_connections fd handle =
  let active = ref 0 in
  let freed = Lwt_condition.create () in
  let failures = repeated () and full = repeated () in
  let failing = ref false in
  (* At most [max_connections] at once: the next one waits in the listen
     queue until one closes. *)
  let rec slot first =
    if !active < max_connections then Lwt.return_unit
    else (
      if first then
        warn_repeated full (fun m times ->
            m "%s: %d connections are open; new ones wait%s" name !active
              (if times > 1 then
                 Printf.sprintf " (%d times in the last minute)" times
               else ""));
      let* () = Lwt_condition.wait freed in
      slot false)
  in
  let rec loop () =
    let* () = slot true in
    let* accepted =
      Lwt.catch
        (fun () -> Lwt.map Option.some (Lwt_unix.accept fd))
        (function
          | Lwt.Canceled as e -> Lwt.fail e
          | e ->
              failing := true;
              warn_repeated failures (fun m times ->
                  m "%s: accept: %s%s" name (Printexc.to_string e)
                    (if times > 1 then
                       Printf.sprintf " (%d times in the last minute)" times
                     else ""));
              let+ () = Lwt_unix.sleep 0.1 in
              None)
    in
    (match accepted with
    | Some (client, addr) ->
        if !failing then (
          failing := false;
          Log.info (fun m -> m "%s: accept works again" name));
        incr active;
        Lwt.async (fun () ->
            Lwt.finalize
              (fun () ->
                Lwt.catch
                  (fun () -> handle client addr)
                  (fun e ->
                    Log.debug (fun m ->
                        m "%s: connection: %s" name (Printexc.to_string e));
                    Lwt.return_unit))
              (fun () ->
                decr active;
                Lwt_condition.signal freed ();
                Lwt.return_unit))
    | None -> ());
    loop ()
  in
  loop ()
