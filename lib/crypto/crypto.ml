let init_rng () = Mirage_crypto_rng_unix.use_default ()
let random n = Mirage_crypto_rng.generate n

(* Base64url and hex *)

let b64_chars =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

let base64url s =
  let n = String.length s in
  let b = Buffer.create ((n + 2) / 3 * 4) in
  let byte i = if i < n then Char.code s.[i] else 0 in
  let rec go i =
    if i < n then (
      let x = (byte i lsl 16) lor (byte (i + 1) lsl 8) lor byte (i + 2) in
      let c k = b64_chars.[(x lsr (18 - (6 * k))) land 63] in
      Buffer.add_char b (c 0);
      Buffer.add_char b (c 1);
      if i + 1 < n then Buffer.add_char b (c 2);
      if i + 2 < n then Buffer.add_char b (c 3);
      go (i + 3))
  in
  go 0;
  Buffer.contents b

let base64url_decode s =
  let value c =
    match String.index_opt b64_chars c with
    | Some v -> Ok v
    | None -> Error "invalid base64url"
  in
  let n = String.length s in
  if n mod 4 = 1 then Error "invalid base64url length"
  else
    let b = Buffer.create (n * 3 / 4) in
    let rec go i =
      if i >= n then Ok (Buffer.contents b)
      else
        let chunk = min 4 (n - i) in
        let rec vals j acc =
          if j = chunk then Ok (List.rev acc)
          else Result.bind (value s.[i + j]) (fun v -> vals (j + 1) (v :: acc))
        in
        match vals 0 [] with
        | Error e -> Error e
        | Ok vs ->
            let x =
              List.fold_left (fun acc v -> (acc lsl 6) lor v) 0 vs
              lsl (6 * (4 - chunk))
            in
            for k = 0 to chunk - 2 do
              Buffer.add_char b (Char.chr ((x lsr (16 - (8 * k))) land 0xff))
            done;
            go (i + 4)
    in
    go 0

let hex s =
  String.concat ""
    (List.map
       (fun c -> Printf.sprintf "%02x" (Char.code c))
       (List.of_seq (String.to_seq s)))

let equal a b =
  let la = String.length a and lb = String.length b in
  let diff = ref (la lxor lb) in
  for i = 0 to min la lb - 1 do
    diff := !diff lor (Char.code a.[i] lxor Char.code b.[i])
  done;
  !diff = 0

(* scrypt *)

type scrypt_params = { log_n : int; r : int; p : int }

let default_scrypt = { log_n = 17; r = 8; p = 1 }

exception Scrypt_failed

let () =
  Printexc.register_printer (function
    | Scrypt_failed -> Some "scrypt could not be computed"
    | _ -> None)

external openssl_scrypt :
  password:string -> salt:string -> n:int -> r:int -> p:int -> string option
  = "keystile_scrypt"

let scrypt { log_n; r; p } ~password ~salt =
  match openssl_scrypt ~password ~salt ~n:(1 lsl log_n) ~r ~p with
  | Some key -> key
  | None -> raise Scrypt_failed

(* Sealing *)

module G = Mirage_crypto.AES.GCM

type key = G.key

let key_size = 32
let nonce_size = 12
let version = '\001'

let key_of_string s =
  if String.length s <> key_size then Error "a key is 32 bytes"
  else Ok (G.of_secret s)

let generate_key () =
  let raw = random key_size in
  (G.of_secret raw, raw)

let seal key ~context plaintext =
  let nonce = random nonce_size in
  let ct = G.authenticate_encrypt ~key ~nonce ~adata:context plaintext in
  String.make 1 version ^ nonce ^ ct

let open_ key ~context sealed =
  let n = String.length sealed in
  if n < 1 + nonce_size + G.tag_size then Error "sealed data is too short"
  else if sealed.[0] <> version then Error "unknown sealed data version"
  else
    let nonce = String.sub sealed 1 nonce_size in
    let ct = String.sub sealed (1 + nonce_size) (n - 1 - nonce_size) in
    match G.authenticate_decrypt ~key ~nonce ~adata:context ct with
    | Some p -> Ok p
    | None -> Error "cannot decrypt: wrong key or context, or changed data"

(* The data key *)

type wrapped_dek = { params : scrypt_params; salt : string; sealed : string }

let dek_context = "keystile:dek"

let wrap_dek ?(params = default_scrypt) ~password dek =
  let salt = random 16 in
  let kek = G.of_secret (scrypt params ~password ~salt) in
  { params; salt; sealed = seal kek ~context:dek_context dek }

let unwrap_dek ~password { params; salt; sealed } =
  let kek = G.of_secret (scrypt params ~password ~salt) in
  match open_ kek ~context:dek_context sealed with
  | Ok dek -> key_of_string dek
  | Error _ -> Error "wrong master password"

let rewrap_dek ?params ~password ~new_password
    ({ params = old; salt; sealed } as w) =
  let kek = G.of_secret (scrypt old ~password ~salt) in
  match open_ kek ~context:dek_context sealed with
  | Ok dek ->
      let params = Option.value params ~default:w.params in
      Ok (wrap_dek ~params ~password:new_password dek)
  | Error _ -> Error "wrong master password"

(* Tokens *)

type token_kind = Ui_session | Api | Run | Proxy_session | Agent

let token_prefix = function
  | Ui_session -> "ks_ui_"
  | Api -> "ks_api_"
  | Run -> "ks_run_"
  | Proxy_session -> "ks_sess_"
  | Agent -> "ks_agent_"

let new_token kind = token_prefix kind ^ base64url (random 32)

let token_kind t =
  List.find_opt
    (fun k -> String.starts_with ~prefix:(token_prefix k) t)
    [ Ui_session; Api; Run; Proxy_session; Agent ]

let hash_token t = Digestif.SHA256.(to_hex (digest_string t))

(* Passwords *)

let format_params { log_n; r; p } = Printf.sprintf "ln=%d,r=%d,p=%d" log_n r p

let parse_params s =
  match String.split_on_char ',' s with
  | [ ln; r; p ] -> (
      let field name kv =
        match String.split_on_char '=' kv with
        | [ k; v ] when k = name -> int_of_string_opt v
        | _ -> None
      in
      match (field "ln" ln, field "r" r, field "p" p) with
      | Some log_n, Some r, Some p
        when log_n >= 1 && log_n <= 24 && r >= 1 && r <= 32 && p >= 1 && p <= 16
             (* RFC 7914, section 2: N is less than 2^(128 * r / 8). *)
             && log_n < 16 * r ->
          Some { log_n; r; p }
      | _ -> None)
  | _ -> None

let format_scrypt = format_params
let parse_scrypt = parse_params

let hash_password ?(params = default_scrypt) password =
  let salt = random 16 in
  let h = scrypt params ~password ~salt in
  Printf.sprintf "$scrypt$%s$%s$%s" (format_params params) (base64url salt)
    (base64url h)

let parse_hash hash =
  match String.split_on_char '$' hash with
  | [ ""; "scrypt"; params; salt; h ] -> (
      match
        (parse_params params, base64url_decode salt, base64url_decode h)
      with
      | Some params, Ok salt, Ok h when String.length h = 32 ->
          Some (params, salt, h)
      | _ -> None)
  | _ -> None

let verify_password password ~hash =
  match parse_hash hash with
  | None -> false
  | Some (params, salt, h) -> equal (scrypt params ~password ~salt) h

let needs_rehash ?(params = default_scrypt) hash =
  match parse_hash hash with None -> true | Some (p, _, _) -> p <> params
