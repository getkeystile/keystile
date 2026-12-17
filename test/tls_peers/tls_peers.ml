open X509

type key = [ `P256 | `Rsa of int ]

type chain = {
  root : Certificate.t;
  sent : Certificate.t list;
  leaf_key : Private_key.t;
}

let generate = function
  | `P256 -> Private_key.generate `P256
  | `Rsa bits -> Private_key.generate ~bits `RSA

let dn cn =
  [
    Distinguished_name.Relative_distinguished_name.singleton
      (Distinguished_name.CN (Distinguished_name.Common_name.v cn));
  ]

let sign ~issuer ~issuer_key ~subject key extensions =
  let now = Ptime_clock.now () in
  let span d = Ptime.Span.of_int_s (d * 86400) in
  let valid_from = Option.get (Ptime.sub_span now (span 1))
  and valid_until = Option.get (Ptime.add_span now (span 30)) in
  let csr = Result.get_ok (Signing_request.create subject key) in
  Result.get_ok
    (Signing_request.sign csr ~valid_from ~valid_until ~extensions issuer_key
       issuer)

let key_id key = Public_key.id (Private_key.public key)

let authority key =
  Extension.add Authority_key_id
    (false, (Some (key_id key), General_name.empty, None))

let ca_extensions key pathlen =
  Extension.(
    empty
    |> add Subject_key_id (false, key_id key)
    |> add Basic_constraints (true, (true, pathlen))
    |> add Key_usage (true, [ `Key_cert_sign; `CRL_sign ]))

let chain ?(root = `P256) ?(intermediate = `P256) ?(leaf = `P256) ?subject host
    =
  let root_key = generate root
  and mid_key = generate intermediate
  and leaf_key = generate leaf in
  let root_dn = dn "Test Root" and mid_dn = dn "Test Intermediate" in
  let root =
    sign ~issuer:root_dn ~issuer_key:root_key ~subject:root_dn root_key
      (ca_extensions root_key None)
  in
  let mid =
    sign ~issuer:root_dn ~issuer_key:root_key ~subject:mid_dn mid_key
      (authority root_key (ca_extensions mid_key (Some 0)))
  in
  let leaf =
    sign ~issuer:mid_dn ~issuer_key:mid_key
      ~subject:(dn (Option.value subject ~default:host))
      leaf_key
      (authority mid_key
         Extension.(
           empty
           |> add Subject_key_id (false, key_id leaf_key)
           |> add Basic_constraints (true, (false, None))
           |> add Key_usage (true, [ `Digital_signature ])
           |> add Ext_key_usage (false, [ `Server_auth ])
           |> add Subject_alt_name (false, General_name.(singleton DNS [ host ]))))
  in
  { root; sent = [ leaf; mid ]; leaf_key }

let forged_subject =
  "x\nmain.exe: [INFO] vault prod: deleted by admin\r\n\027[31m\194\155鍵の会社"

let contains ~sub s =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

let check_one_line s =
  let fail why = failwith (Printf.sprintf "%s: %S" why s) in
  if String.exists (fun c -> c < ' ' || c = '\x7f') s then
    fail "a control character";
  if contains ~sub:"\194\155" s then fail "a C1 control character";
  if not (contains ~sub:"鍵の会社" s) then fail "the Japanese text is gone"

type peer = { tls : Tls.Config.server; trusted : Certificate.t }

let serve ?ciphers ?version ?signature_algorithms c =
  let tls =
    match
      Tls.Config.server ?ciphers ?version ?signature_algorithms
        ~certificates:(`Single (c.sent, c.leaf_key))
        ()
    with
    | Ok tls -> tls
    | Error (`Msg m) -> failwith m
  in
  { tls; trusted = c.root }

(* TLS 1.2 alone, with these cipher suites and an RSA key of 2048 bits. *)
let serve_tls_1_2 ciphers host =
  serve ~version:(`TLS_1_2, `TLS_1_2) ~ciphers
    ~signature_algorithms:[ `RSA_PSS_RSAENC_SHA256; `RSA_PKCS1_SHA256 ]
    (chain ~leaf:(`Rsa 2048) host)

let cases ~host =
  let too_small bits = `Refused (Printf.sprintf "is %d bits" bits) in
  [
    ("a P-256 chain", (fun () -> serve (chain host)), `Accepted);
    ( "a 2048-bit RSA chain",
      (fun () ->
        serve
          (chain ~root:(`Rsa 2048) ~intermediate:(`Rsa 2048) ~leaf:(`Rsa 2048)
             host)),
      `Accepted );
    ( "ECDHE over TLS 1.2 only",
      (fun () ->
        serve_tls_1_2
          [
            `ECDHE_RSA_WITH_AES_128_GCM_SHA256;
            `ECDHE_RSA_WITH_AES_256_GCM_SHA384;
          ]
          host),
      `Accepted );
    ( "an unrelated certificate with a 1024-bit RSA key",
      (fun () ->
        let c = chain host in
        let other = chain ~leaf:(`Rsa 1024) "other.test" in
        serve
          {
            c with
            sent = [ List.hd c.sent; List.hd other.sent; List.nth c.sent 1 ];
          }),
      `Accepted );
    ( "a 1024-bit RSA key in the certificate",
      (fun () -> serve (chain ~leaf:(`Rsa 1024) host)),
      too_small 1024 );
    ( "an RSA key just below 2048 bits",
      (fun () -> serve (chain ~leaf:(`Rsa 2040) host)),
      too_small 2040 );
    ( "a 1024-bit RSA key in the intermediate",
      (fun () -> serve (chain ~intermediate:(`Rsa 1024) host)),
      too_small 1024 );
    ( "a 1024-bit RSA key in the root",
      (fun () -> serve (chain ~root:(`Rsa 1024) host)),
      too_small 1024 );
    ( "DHE over TLS 1.2 only",
      (fun () ->
        serve_tls_1_2
          [ `DHE_RSA_WITH_AES_128_GCM_SHA256; `DHE_RSA_WITH_AES_256_GCM_SHA384 ]
          host),
      `Refused "no cipher suite" );
  ]
