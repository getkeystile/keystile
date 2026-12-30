(** scrypt takes a fraction of a second and 128 MiB, so it runs in a thread,
    away from the event loop, and one at a time. See ADR 051. *)

val run : (unit -> 'a) -> 'a Lwt.t
(** Waits for the slot, then runs the function in a thread. The slot is free
    again when it returns or raises, and the promise fails with what it raised.
*)
