open X509

type t = {
  cert : Certificate.t;
  key : Private_key.t;
  key_id : string;
  leaf_key : Private_key.t;
  cache : (string, Certificate.t) Hashtbl.t;
}

let ( let* ) = Result.bind
let msg = function Ok x -> Ok x | Error (`Msg m) -> Error m

let sign_error r =
  Result.map_error (fun e -> Fmt.str "%a" Validation.pp_signature_error e) r

let days n = Ptime.Span.of_int_s (n * 86400)
let hours n = Ptime.Span.of_int_s (n * 3600)
let add t s = Option.value ~default:t (Ptime.add_span t s)
let sub t s = Option.value ~default:t (Ptime.sub_span t s)

let dn cn =
  [
    Distinguished_name.Relative_distinguished_name.singleton
      (Distinguished_name.CN (Distinguished_name.Common_name.v cn));
  ]

let make cert key =
  {
    cert;
    key;
    key_id = Public_key.id (Private_key.public key);
    leaf_key = Private_key.generate `P256;
    cache = Hashtbl.create 64;
  }

let create ~now =
  let key = Private_key.generate `P256 in
  let suffix = Keystile_crypto.Crypto.hex (Keystile_crypto.Crypto.random 4) in
  let subject = dn ("keystile CA " ^ suffix) in
  let* csr = msg (Signing_request.create subject key) in
  let extensions =
    Extension.(
      empty
      |> add Basic_constraints (true, (true, Some 0))
      |> add Key_usage (true, [ `Key_cert_sign; `CRL_sign; `Digital_signature ])
      |> add Subject_key_id (false, Public_key.id (Private_key.public key)))
  in
  let* cert =
    sign_error
      (Signing_request.sign csr
         ~valid_from:(sub now (hours 1))
         ~valid_until:(add now (days 3650))
         ~extensions key subject)
  in
  Ok (make cert key)

let certificate t = t.cert
let certificate_pem t = Certificate.encode_pem t.cert
let to_pem t = (Certificate.encode_pem t.cert, Private_key.encode_pem t.key)

let of_pem ~cert ~key =
  let* cert = msg (Certificate.decode_pem cert) in
  let* key = msg (Private_key.decode_pem key) in
  Ok (make cert key)

let ipv4_octets host =
  match List.map int_of_string_opt (String.split_on_char '.' host) with
  | [ Some a; Some b; Some c; Some d ] ->
      Some (String.init 4 (fun i -> Char.chr [| a; b; c; d |].(i)))
  | _ -> None

let issue t ~now host =
  let* csr = msg (Signing_request.create (dn host) t.leaf_key) in
  let san =
    match ipv4_octets host with
    | Some ip -> General_name.(singleton IP [ ip ])
    | None -> General_name.(singleton DNS [ host ])
  in
  let extensions =
    Extension.(
      empty
      |> add Basic_constraints (true, (false, None))
      |> add Key_usage (true, [ `Digital_signature; `Key_encipherment ])
      |> add Ext_key_usage (false, [ `Server_auth ])
      |> add Subject_alt_name (false, san)
      |> add Authority_key_id (false, (Some t.key_id, General_name.empty, None))
      |> add Subject_key_id
           (false, Public_key.id (Private_key.public t.leaf_key)))
  in
  let _, ca_until = Certificate.validity t.cert in
  let until = add now (days 7) in
  let until = if Ptime.is_later until ~than:ca_until then ca_until else until in
  sign_error
    (Signing_request.sign csr
       ~valid_from:(sub now (hours 1))
       ~valid_until:until ~extensions t.key
       (Certificate.subject t.cert))

let leaf t ~now host =
  let fresh cert =
    let _, until = Certificate.validity cert in
    Ptime.is_later until ~than:(add now (days 1))
  in
  match Hashtbl.find_opt t.cache host with
  | Some cert when fresh cert -> Ok (cert, t.leaf_key)
  | _ ->
      let* cert = issue t ~now host in
      Hashtbl.replace t.cache host cert;
      Ok (cert, t.leaf_key)

let key_context = "keystile:ca-key"

let load_or_create store dek =
  let open Lwt.Syntax in
  let module S = Keystile_store.Store in
  let module C = Keystile_crypto.Crypto in
  let* stored = S.get_ca store in
  match stored with
  | Error e -> Lwt.return (Error (S.error_message e))
  | Ok (Some { cert_pem; key_ciphertext }) ->
      Lwt.return
        (Result.bind (C.open_ dek ~context:key_context key_ciphertext)
           (fun key -> of_pem ~cert:cert_pem ~key))
  | Ok None -> (
      match create ~now:(Ptime_clock.now ()) with
      | Error e -> Lwt.return (Error e)
      | Ok ca -> (
          let cert_pem, key_pem = to_pem ca in
          let key_ciphertext = C.seal dek ~context:key_context key_pem in
          let+ r = S.set_ca store { cert_pem; key_ciphertext } in
          match r with Ok () -> Ok ca | Error e -> Error (S.error_message e)))
