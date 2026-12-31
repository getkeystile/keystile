(** Limits password attempts within 15 minutes: 5 failures for an email from one
    client address (for IPv6, one /64), 20 for an email from any address, and
    100 from one address across emails. After that, attempts with that key are
    refused until the window ends. *)

type t

val create : unit -> t

type key

type password =
  | Login  (** a user's own password *)
  | Master  (** the master password, as a user gives it *)

val keys : password -> client:string -> email:string -> key list
(** The keys of an attempt: its email, its client address (from [Dream.client])
    and email together, and its client address. Each password has its own keys
    of the first two, and all share that of the address. *)

val reserve : t -> now:Ptime.t -> key list -> bool
(** Whether an attempt may go on. If so, it is counted as failed at once, so
    that attempts sent together cannot all pass before one of them fails. *)

val succeeded : t -> key list -> unit
(** Clears the keys of an attempt that succeeded. *)

val address : string -> string
(** The address of a client given by [Dream.client], without the port. *)

val client_key : string -> string
(** The key of a client given by [Dream.client], without the port, which changes
    with each connection. IPv6 addresses count by their /64. *)
