let v4_blocked =
  List.map Ipaddr.V4.Prefix.of_string_exn
    [
      "0.0.0.0/8";
      "10.0.0.0/8";
      "100.64.0.0/10";
      "127.0.0.0/8";
      "169.254.0.0/16";
      "172.16.0.0/12";
      "192.0.0.0/24";
      "192.0.2.0/24";
      "192.168.0.0/16";
      "198.18.0.0/15";
      "198.51.100.0/24";
      "203.0.113.0/24";
      "224.0.0.0/4";
      "240.0.0.0/4";
    ]

let v6_blocked =
  List.map Ipaddr.V6.Prefix.of_string_exn
    [
      "::/128";
      "::1/128";
      "64:ff9b::/96";
      "64:ff9b:1::/48";
      "100::/64";
      "2001:db8::/32";
      "fc00::/7";
      "fe80::/10";
      "fec0::/10";
      "ff00::/8";
    ]

let forbidden_v4 a = List.exists (Ipaddr.V4.Prefix.mem a) v4_blocked

let forbidden = function
  | Ipaddr.V4 a -> forbidden_v4 a
  | Ipaddr.V6 a -> (
      match Ipaddr.v4_of_v6 a with
      | Some v4 -> forbidden_v4 v4
      | None -> List.exists (Ipaddr.V6.Prefix.mem a) v6_blocked)

(* Each family is matched only against blocks of its own: Ipaddr.Prefix.mem
   would match an IPv4 address against an IPv6 block as ::ffff:a.b.c.d, so
   that ::/0 would allow every IPv4 address. An IPv4 address mapped into IPv6
   is matched as the IPv4 address, as [forbidden] does. *)
let in_prefixes prefixes a =
  let a =
    match a with
    | Ipaddr.V6 v6 -> (
        match Ipaddr.v4_of_v6 v6 with Some v4 -> Ipaddr.V4 v4 | None -> a)
    | Ipaddr.V4 _ -> a
  in
  List.exists
    (fun p ->
      match (a, p) with
      | Ipaddr.V4 a, Ipaddr.V4 p -> Ipaddr.V4.Prefix.mem a p
      | Ipaddr.V6 a, Ipaddr.V6 p -> Ipaddr.V6.Prefix.mem a p
      | _ -> false)
    prefixes

let allowed ~allow a = (not (forbidden a)) || in_prefixes allow a
let mapped = Ipaddr.V6.Prefix.of_string_exn "::ffff:0:0/96"

let prefix_of_string s =
  let p =
    match Ipaddr.Prefix.of_string s with
    | Ok (Ipaddr.V4 p) -> Ok (Ipaddr.V4 (Ipaddr.V4.Prefix.prefix p))
    | Ok (Ipaddr.V6 p) -> Ok (Ipaddr.V6 (Ipaddr.V6.Prefix.prefix p))
    | Error _ -> (
        match Ipaddr.of_string s with
        | Ok a -> Ok (Ipaddr.Prefix.of_addr a)
        | Error _ -> Error (s ^ " is not an IP address or a CIDR block"))
  in
  match p with
  | Ok (Ipaddr.V6 v6) when Ipaddr.V6.Prefix.subset ~subnet:v6 ~network:mapped ->
      Error
        (s
       ^ " is in ::ffff:0:0/96 (IPv4 addresses mapped into IPv6); write it as \
          IPv4")
  | p -> p
