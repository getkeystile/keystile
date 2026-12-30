open Lwt.Syntax

let slot = Lwt_mutex.create ()

(* [detach] does not pass on every exception, and the slot would then never be
   free again, so the thread itself returns what [f] raised. *)
let run f =
  Lwt_mutex.with_lock slot @@ fun () ->
  let* r =
    Lwt_preemptive.detach (fun () -> try Ok (f ()) with e -> Error e) ()
  in
  match r with Ok x -> Lwt.return x | Error e -> Lwt.fail e
