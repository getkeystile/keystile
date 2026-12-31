(* Failed password attempts, counted per key within a window. A login is
   refused when any of its keys has reached its own limit. *)

(* Per pair of address and email: a few tries. *)
let max_failures = 5

(* Per email from any address: more, so that failures from one address do
   not lock the owner out everywhere at once. *)
let max_email_failures = 20

(* Per address alone, across emails: high enough that someone who shares the
   address (a reverse proxy, another local user) cannot lock the owner out by
   failing with other emails, low enough to stop guessing across emails. *)
let max_client_failures = 100

(* Dream.client is "address:port"; the port changes with each connection. *)
let address client =
  if String.length client > 0 && client.[0] = '[' then
    match String.index_opt client ']' with
    | Some i -> String.sub client 1 (i - 1)
    | None -> client
  else
    match String.rindex_opt client ':' with
    | Some i
      when i + 1 < String.length client
           && String.for_all
                (fun c -> c >= '0' && c <= '9')
                (String.sub client (i + 1) (String.length client - i - 1)) ->
        String.sub client 0 i
    | _ -> client

(* One IPv6 host usually has a whole /64, and could change its address for
   each attempt: all of it counts as one client. *)
let network client =
  let a = address client in
  match Ipaddr.of_string a with
  | Ok (Ipaddr.V6 v6) when Ipaddr.v4_of_v6 v6 = None ->
      Ipaddr.V6.(to_string (Prefix.network (Prefix.make 64 v6))) ^ "/64"
  | _ -> a

let client_key client = "client:" ^ network client

type key = { name : string; limit : int }
type password = Login | Master

(* The password is in the names before the email, which a login gives as it
   likes, so no email gives the name of another password. *)
let keys password ~client ~email =
  let email = String.lowercase_ascii email in
  let of_password =
    match password with Login -> "" | Master -> "master-password-"
  in
  [
    { name = of_password ^ "email:" ^ email; limit = max_email_failures };
    {
      name = of_password ^ "pair:" ^ network client ^ "\000" ^ email;
      limit = max_failures;
    };
    { name = client_key client; limit = max_client_failures };
  ]

let window = Ptime.Span.of_int_s (15 * 60)

type entry = { mutable count : int; mutable since : Ptime.t }
type t = (string, entry) Hashtbl.t

let create () = Hashtbl.create 16

let expired ~now e =
  match Ptime.add_span e.since window with
  | Some until -> Ptime.is_later now ~than:until
  | None -> true

let allowed t ~now keys =
  List.for_all
    (fun k ->
      match Hashtbl.find_opt t k.name with
      | None -> true
      | Some e when expired ~now e ->
          Hashtbl.remove t k.name;
          true
      | Some e -> e.count < k.limit)
    keys

let failed t ~now keys =
  if Hashtbl.length t > 10_000 then
    Hashtbl.filter_map_inplace
      (fun _ e -> if expired ~now e then None else Some e)
      t;
  List.iter
    (fun k ->
      match Hashtbl.find_opt t k.name with
      | Some e when not (expired ~now e) -> e.count <- e.count + 1
      | _ -> Hashtbl.replace t k.name { count = 1; since = now })
    keys

(* Checks and counts in one step, with nothing in between that could let
   another attempt in: attempts sent at the same time cannot all pass the
   check before the first of them has failed. *)
let reserve t ~now keys =
  if allowed t ~now keys then (
    failed t ~now keys;
    true)
  else false

let succeeded t keys = List.iter (fun k -> Hashtbl.remove t k.name) keys
