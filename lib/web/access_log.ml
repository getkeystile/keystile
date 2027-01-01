open Lwt.Syntax

let src = Logs.Src.create "keystile.web" ~doc:"keystile Web API and UI"

module Log = (val Logs.src_log src : Logs.LOG)

let printable = Keystile_core.Request_syntax.printable

(* The path of the target, up to its query. *)
let path req =
  let t = Dream.target req in
  match String.index_opt t '?' with Some i -> String.sub t 0 i | None -> t

let middleware handler req =
  let start = Unix.gettimeofday () in
  let meth = printable (Dream.method_to_string (Dream.method_ req))
  and path = printable (path req) in
  let ms () = (Unix.gettimeofday () -. start) *. 1000. in
  Lwt.catch
    (fun () ->
      let+ resp = handler req in
      Log.info (fun m ->
          m "%s %s %s %d in %.0f ms" (Dream.client req) meth path
            (Dream.status_to_int (Dream.status resp))
            (ms ()));
      resp)
    (fun e ->
      Log.err (fun m ->
          m "%s %s %s failed in %.0f ms: %s" (Dream.client req) meth path
            (ms ()) (Printexc.to_string e));
      Lwt.fail e)
