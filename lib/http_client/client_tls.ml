let min_rsa_bits = 2048

(* A server writes what it likes in its certificate, and the errors of x509
   show it: control characters (line separators too) and bytes that are not
   UTF-8 become %XX, as in the request log, so that an error stays on one line
   of a log. Other text stays as it is, and escaping twice changes nothing. *)
let printable s =
  let b = Buffer.create (String.length s) in
  let rec go i =
    if i < String.length s then (
      let d = String.get_utf_8_uchar s i in
      let n = Uchar.utf_decode_length d in
      let u = Uchar.to_int (Uchar.utf_decode_uchar d) in
      let control =
        u < 0x20 || (u >= 0x7f && u < 0xa0) || u = 0x2028 || u = 0x2029
      in
      let bytes = String.sub s i n in
      if Uchar.utf_decode_is_valid d && not control then
        Buffer.add_string b bytes
      else String.iter (fun c -> Printf.bprintf b "%%%02X" (Char.code c)) bytes;
      go (i + n))
  in
  go 0;
  Buffer.contents b

let check_key cert =
  match X509.Certificate.public_key cert with
  | `RSA key when Mirage_crypto_pk.Rsa.pub_bits key < min_rsa_bits ->
      let subject =
        printable
          (Fmt.to_to_string X509.Distinguished_name.pp
             (X509.Certificate.subject cert))
      in
      Error
        (`Msg
           (Printf.sprintf
              "the RSA key of the certificate \"%s\" is %d bits, and keystile \
               needs %d at least"
              subject
              (Mirage_crypto_pk.Rsa.pub_bits key)
              min_rsa_bits))
  | `RSA _ | `ED25519 _ | `P256 _ | `P384 _ | `P521 _ -> Ok ()

let check_keys certs =
  List.fold_left
    (fun acc cert -> Result.bind acc (fun () -> check_key cert))
    (Ok ()) certs

let authenticator (inner : X509.Authenticator.t) : X509.Authenticator.t =
 fun ?ip ~host sent ->
  match inner ?ip ~host sent with
  | Error _ as e -> e
  | Ok path as ok ->
      (* Without a path (an authenticator by fingerprint, say), all that was
         sent. *)
      let used =
        match path with
        | Some (chain, anchor) -> chain @ [ anchor ]
        | None -> sent
      in
      Result.bind (check_keys used) (fun () -> ok)

(* ECDHE over TLS 1.2, and all of TLS 1.3 ([ecdhe] is true for them). A DHE
   cipher suite of TLS 1.2 lets the server choose the group, and ocaml-tls
   takes 1024 bits; the groups of TLS 1.3 are named, from 2048 bits on. *)
let ciphers = List.filter Tls.Ciphersuite.ecdhe Tls.Config.Ciphers.default

let config ~authenticator:inner ?peer_name ?ip ?alpn_protocols () =
  Tls.Config.client ~authenticator:(authenticator inner) ~ciphers ?peer_name ?ip
    ?alpn_protocols ()

let no_common_suite =
  ": it may have no cipher suite in common with keystile, which needs TLS 1.3, \
   or ECDHE over TLS 1.2"

let alert_message a =
  let alert = Tls.Packet.alert_type_to_string a in
  match a with
  | Tls.Packet.HANDSHAKE_FAILURE ->
      "the server answered " ^ alert ^ no_common_suite
  | _ -> "the server answered " ^ alert

exception Closed

let closed_message =
  "the server closed the connection during the handshake" ^ no_common_suite

let () =
  Printexc.register_printer (function
    | Closed -> Some closed_message
    | _ -> None)

(* Tls_lwt answers the server's alert before it raises it. When the server has
   closed by then, the answer fails, and that error comes instead. *)
let handshake config ?host ?ip fd =
  Lwt.catch
    (fun () -> Tls_lwt.Unix.client_of_fd config ?host ?ip fd)
    (function
      | End_of_file | Unix.Unix_error ((EPIPE | ECONNRESET), _, _) ->
          Lwt.fail Closed
      | e -> Lwt.reraise e)

let failure = function
  | Tls_lwt.Tls_failure f -> Some (printable (Tls.Engine.string_of_failure f))
  | Tls_lwt.Tls_alert a -> Some (alert_message a)
  | Closed -> Some closed_message
  | _ -> None
