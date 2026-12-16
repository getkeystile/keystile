(** The client's address behind a trusted reverse proxy, from [X-Forwarded-For].
    See "Ways to authenticate" in
    [site/src/content/docs/how-it-works/authentication.md]. *)

val prefix_of_string : string -> (Ipaddr.Prefix.t, string) result
(** A range in CIDR notation, such as [127.0.0.1/32], or a single address. A
    range of length 0, such as [0.0.0.0/0], is refused. *)

val client :
  trusted:Ipaddr.Prefix.t list -> peer:string -> string list -> string
(** The client of a request from [peer] (as [Dream.client] gives it) with these
    [X-Forwarded-For] headers. Unless [peer] is in a [trusted] range, [peer]
    itself. Otherwise the addresses are read from the right, past those in a
    [trusted] range, and the first other one is the client; when all of them are
    trusted, the leftmost. With no header, or when an entry read before the
    client is not an address, [peer]. *)

val middleware : Ipaddr.Prefix.t list -> Dream.middleware
(** Replaces [Dream.client] with {!client}, so that the limits on logins and the
    log count the client, not the proxy. With no ranges, it changes nothing. *)

val socket_client : trusted:Ipaddr.Prefix.t list -> string list -> string
(** The client of a request that came through the Unix socket of the Web
    listener: as {!client} with a trusted peer, which is ["unix"] when the
    header gives no address. *)

val socket_middleware : Ipaddr.Prefix.t list -> Dream.middleware
(** Replaces [Dream.client] with {!socket_client}. *)
