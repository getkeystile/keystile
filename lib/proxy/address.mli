(** Upstream addresses that the proxy refuses to connect to, so that an agent
    cannot reach the host's own services or a cloud metadata endpoint through
    it. *)

val forbidden : Ipaddr.t -> bool
(** Loopback, private, link-local (which includes the metadata address
    169.254.169.254), shared (100.64.0.0/10), unspecified, multicast, reserved
    and broadcast addresses, IPv6 unique local and link-local addresses, and
    IPv4 addresses mapped into IPv6 that are any of these. *)

val allowed : allow:Ipaddr.Prefix.t list -> Ipaddr.t -> bool
(** Not {!forbidden}, or in one of [allow]. The address is the one that the host
    name resolved to, which the proxy then connects to. IPv4 addresses, and IPv4
    addresses mapped into IPv6, are matched only against IPv4 blocks, and IPv6
    addresses only against IPv6 blocks: [::/0] allows no IPv4 address. *)

val prefix_of_string : string -> (Ipaddr.Prefix.t, string) result
(** A CIDR block such as [10.1.0.0/16], or one address such as [10.1.2.3]. A
    block inside [::ffff:0:0/96] is refused: IPv4 is written as IPv4. *)
