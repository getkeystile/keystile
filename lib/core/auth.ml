type t =
  | Bearer of { token : string }
  | Basic of { username : string; password : string option }
  | Api_key of { key : string; header : string; prefix : string }
  | Headers of (string * Template.t) list
  | No_auth

(* RFC 9110 token characters. *)
let is_tchar c =
  (c >= 'a' && c <= 'z')
  || (c >= 'A' && c <= 'Z')
  || (c >= '0' && c <= '9')
  || String.contains "!#$%&'*+-.^_`|~" c

let valid_header_name h = h <> "" && String.for_all is_tchar h

(* Headers that the proxy manages itself. *)
let reserved_header h =
  List.mem (String.lowercase_ascii h)
    [
      "host";
      "content-length";
      "transfer-encoding";
      "connection";
      "upgrade";
      "proxy-authorization";
      "te";
      "trailer";
      "keep-alive";
      "proxy-connection";
    ]

let check_header h =
  if not (valid_header_name h) then Error ("invalid header name: " ^ h)
  else if reserved_header h then Error ("header cannot be set: " ^ h)
  else Ok ()

let check_key k = Result.map ignore (Name.validate_credential_key k)

let keys = function
  | Bearer { token } -> [ token ]
  | Basic { username; password = None } -> [ username ]
  | Basic { username; password = Some p } ->
      if p = username then [ username ] else [ username; p ]
  | Api_key { key; _ } -> [ key ]
  | Headers hs ->
      List.fold_left
        (fun acc (_, t) ->
          List.fold_left
            (fun acc k -> if List.mem k acc then acc else acc @ [ k ])
            acc (Template.keys t))
        [] hs
  | No_auth -> []

let ( let* ) = Result.bind

let validate t =
  let* () =
    List.fold_left
      (fun acc k -> Result.bind acc (fun () -> check_key k))
      (Ok ()) (keys t)
  in
  let* () =
    match t with
    | Api_key { header; _ } -> check_header header
    | Headers [] -> Error "headers must not be empty"
    | Headers hs ->
        let names = List.map (fun (h, _) -> String.lowercase_ascii h) hs in
        let* () =
          List.fold_left
            (fun acc (h, _) -> Result.bind acc (fun () -> check_header h))
            (Ok ()) hs
        in
        if List.length (List.sort_uniq compare names) <> List.length names then
          Error "a header is set twice"
        else Ok ()
    | Bearer _ | Basic _ | No_auth -> Ok ()
  in
  Ok t

let base64_chars =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

let base64 s =
  let n = String.length s in
  let b = Buffer.create ((n + 2) / 3 * 4) in
  let byte i = if i < n then Char.code s.[i] else 0 in
  let rec go i =
    if i < n then (
      let x = (byte i lsl 16) lor (byte (i + 1) lsl 8) lor byte (i + 2) in
      let c k = base64_chars.[(x lsr (18 - (6 * k))) land 63] in
      Buffer.add_char b (c 0);
      Buffer.add_char b (c 1);
      Buffer.add_char b (if i + 1 < n then c 2 else '=');
      Buffer.add_char b (if i + 2 < n then c 3 else '=');
      go (i + 3))
  in
  go 0;
  Buffer.contents b

let safe_value v =
  if String.exists (fun c -> c = '\r' || c = '\n' || c = '\000') v then
    Error "a credential value contains CR, LF or NUL and cannot go in a header"
  else Ok v

let headers t value =
  let header name v = Result.map (fun v -> (name, v)) (safe_value v) in
  match t with
  | Bearer { token } -> [ header "Authorization" ("Bearer " ^ value token) ]
  | Basic { username; password } ->
      let u = value username in
      let p = Option.fold ~none:"" ~some:value password in
      if String.contains u ':' then
        [ Error "a basic auth username cannot contain ':'" ]
      else [ header "Authorization" ("Basic " ^ base64 (u ^ ":" ^ p)) ]
  | Api_key { key; header = name; prefix } ->
      [ header name (prefix ^ value key) ]
  | Headers hs ->
      List.map (fun (name, t) -> header name (Template.render t value)) hs
  | No_auth -> []
