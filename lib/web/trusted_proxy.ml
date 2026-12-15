let prefix_of_string s =
  let s = String.trim s in
  let r =
    if String.contains s '/' then Ipaddr.Prefix.of_string s
    else Result.map Ipaddr.Prefix.of_addr (Ipaddr.of_string s)
  in
  match r with
  | Ok p when Ipaddr.Prefix.bits p > 0 -> Ok p
  | Ok _ -> Error "a range of every address would trust anyone"
  | Error _ -> Error "expected an address range such as 10.0.0.0/8"

(* A dual-stack socket gives IPv4 clients as ::ffff:a.b.c.d. *)
let normalize = function
  | Ipaddr.V6 v6 as a -> (
      match Ipaddr.v4_of_v6 v6 with Some v4 -> Ipaddr.V4 v4 | None -> a)
  | a -> a

let address s =
  Result.to_option (Ipaddr.of_string (String.trim s)) |> Option.map normalize

let is_trusted trusted a = List.exists (Ipaddr.Prefix.mem a) trusted

(* Without a port, in a form that Limiter reads back. *)
let to_client = function
  | Ipaddr.V4 _ as a -> Ipaddr.to_string a
  | Ipaddr.V6 _ as a -> "[" ^ Ipaddr.to_string a ^ "]"

(* From the right: each proxy appends the address it was reached from, so only
   the entries added by trusted proxies are known to be true; anything to the
   left of the first untrusted one was written by the client and is not read.
   An entry that is not an address stops the reading at the peer. *)
let rec from_right trusted ~peer = function
  | [] -> peer
  | e :: rest -> (
      match address e with
      | None -> peer
      | Some a when rest = [] || not (is_trusted trusted a) -> to_client a
      | Some _ -> from_right trusted ~peer rest)

let client ~trusted ~peer headers =
  match address (Limiter.address peer) with
  | Some p when is_trusted trusted p ->
      List.concat_map (String.split_on_char ',') headers
      |> List.rev |> from_right trusted ~peer
  | _ -> peer

(* Only the owner and group of the socket can connect, so whoever sends the
   header is a proxy that the operator let in. *)
let socket_client ~trusted headers =
  List.concat_map (String.split_on_char ',') headers
  |> List.rev
  |> from_right trusted ~peer:"unix"

let socket_middleware trusted handler req =
  Dream.set_client req
    (socket_client ~trusted (Dream.headers req "X-Forwarded-For"));
  handler req

let middleware trusted handler =
  if trusted = [] then handler
  else fun req ->
    Dream.set_client req
      (client ~trusted ~peer:(Dream.client req)
         (Dream.headers req "X-Forwarded-For"));
    handler req
