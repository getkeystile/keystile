open Keystile_core

type t = { host : string; port : int }

let parse_port s =
  match int_of_string_opt s with
  | Some p
    when p >= 1 && p <= 65535
         && String.for_all (fun c -> c >= '0' && c <= '9') s ->
      Ok p
  | _ -> Error (Printf.sprintf "invalid port %S" s)

let normalize host =
  if String.contains host ':' then
    match Ipaddr.V6.of_string host with
    | Ok a -> Ok (Ipaddr.V6.to_string a)
    | Error _ -> Error (Printf.sprintf "invalid host %S" host)
  else Host_pattern.normalize_host host

let of_authority s =
  let ( let* ) = Result.bind in
  let* host, port =
    if String.length s > 0 && s.[0] = '[' then
      match String.index_opt s ']' with
      | Some i when i + 1 < String.length s && s.[i + 1] = ':' ->
          Ok
            ( String.sub s 1 (i - 1),
              String.sub s (i + 2) (String.length s - i - 2) )
      | _ -> Error (Printf.sprintf "invalid authority %S" s)
    else
      match String.rindex_opt s ':' with
      | Some i when not (String.contains (String.sub s 0 i) ':') ->
          Ok (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1))
      | _ -> Error (Printf.sprintf "invalid authority %S, expected host:port" s)
  in
  let* port = parse_port port in
  let* host = normalize host in
  Ok { host; port }

type absolute = {
  target : t;
  scheme : [ `Http | `Https ];
  path : string;
  query : string option;
}

let split_resource r =
  match String.index_opt r '?' with
  | None -> (r, None)
  | Some i ->
      (String.sub r 0 i, Some (String.sub r (i + 1) (String.length r - i - 1)))

let of_absolute s =
  let ( let* ) = Result.bind in
  let lower = String.lowercase_ascii s in
  let* scheme, rest =
    if String.starts_with ~prefix:"http://" lower then
      Ok (`Http, String.sub s 7 (String.length s - 7))
    else if String.starts_with ~prefix:"https://" lower then
      Ok (`Https, String.sub s 8 (String.length s - 8))
    else Error "the request target must be an absolute http URL"
  in
  let cut =
    match (String.index_opt rest '/', String.index_opt rest '?') with
    | Some a, Some b -> Some (min a b)
    | Some a, None | None, Some a -> Some a
    | None, None -> None
  in
  let authority, resource =
    match cut with
    | None -> (rest, "/")
    | Some i -> (String.sub rest 0 i, String.sub rest i (String.length rest - i))
  in
  let resource =
    if String.length resource > 0 && resource.[0] = '?' then "/" ^ resource
    else resource
  in
  let resource =
    match String.index_opt resource '#' with
    | Some i -> String.sub resource 0 i
    | None -> resource
  in
  let* () =
    if String.contains authority '@' then
      Error "a user and password in the URL are not allowed"
    else Ok ()
  in
  let default = match scheme with `Http -> 80 | `Https -> 443 in
  let has_port =
    if String.length authority > 0 && authority.[0] = '[' then
      match String.index_opt authority ']' with
      | Some i -> i + 1 < String.length authority
      | None -> false
    else String.contains authority ':'
  in
  let* target =
    if has_port then of_authority authority
    else
      let host =
        if String.length authority > 1 && authority.[0] = '[' then
          String.sub authority 1 (String.length authority - 2)
        else authority
      in
      let* host = normalize host in
      Ok { host; port = default }
  in
  let path, query = split_resource resource in
  let path = if path = "" then "/" else path in
  Ok { target; scheme; path; query }

let host_header t ~default_port =
  let host =
    if String.contains t.host ':' then "[" ^ t.host ^ "]" else t.host
  in
  if t.port = default_port then host else host ^ ":" ^ string_of_int t.port
