let min_rsa_bits = 2048

let check_key cert =
  match X509.Certificate.public_key cert with
  | `RSA key when Mirage_crypto_pk.Rsa.pub_bits key < min_rsa_bits ->
      let subject =
        Fmt.to_to_string X509.Distinguished_name.pp
          (X509.Certificate.subject cert)
      in
      Error
        (`Msg
           (Printf.sprintf
              "the RSA key of the certificate %S is %d bits, and keystile \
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

let alert_message a =
  let alert = Tls.Packet.alert_type_to_string a in
  match a with
  | Tls.Packet.HANDSHAKE_FAILURE ->
      "the server answered " ^ alert
      ^ ": it may have no cipher suite in common with keystile, which needs \
         TLS 1.3, or ECDHE over TLS 1.2"
  | _ -> "the server answered " ^ alert

let failure = function
  | Tls_lwt.Tls_failure f -> Some (Tls.Engine.string_of_failure f)
  | Tls_lwt.Tls_alert a -> Some (alert_message a)
  | _ -> None
