open Keystile_ca

let ok = function Ok x -> x | Error e -> Alcotest.fail e
let now = Ptime_clock.now ()
let later d = Option.get (Ptime.add_span now (Ptime.Span.of_int_s (d * 86400)))

let verify ca ~at host cert =
  let host =
    Result.to_option (Domain_name.of_string host)
    |> Option.map Domain_name.host_exn
  in
  X509.Validation.verify_chain ~host
    ~time:(fun () -> Some at)
    ~anchors:[ Ca.certificate ca ]
    [ cert ]

let leaf_verifies () =
  let ca = ok (Ca.create ~now) in
  let cert, _ = ok (Ca.leaf ca ~now "api.example.com") in
  (match verify ca ~at:now "api.example.com" cert with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "chain: %a" X509.Validation.pp_chain_error e);
  Alcotest.(check bool)
    "other host" true
    (Result.is_error (verify ca ~at:now "other.example.com" cert));
  Alcotest.(check bool)
    "expired after 7 days" true
    (Result.is_error (verify ca ~at:(later 8) "api.example.com" cert))

let other_ca_rejects () =
  let ca = ok (Ca.create ~now) and other = ok (Ca.create ~now) in
  let cert, _ = ok (Ca.leaf ca ~now "api.example.com") in
  Alcotest.(check bool)
    "other anchor" true
    (Result.is_error (verify other ~at:now "api.example.com" cert))

let cache () =
  let ca = ok (Ca.create ~now) in
  let a, _ = ok (Ca.leaf ca ~now "api.example.com") in
  let b, _ = ok (Ca.leaf ca ~now "api.example.com") in
  Alcotest.(check bool)
    "cached" true
    (X509.Certificate.encode_der a = X509.Certificate.encode_der b);
  let c, _ = ok (Ca.leaf ca ~now:(later 6) "api.example.com") in
  Alcotest.(check bool)
    "renewed" false
    (X509.Certificate.encode_der a = X509.Certificate.encode_der c)

let ip_leaf () =
  let ca = ok (Ca.create ~now) in
  let cert, _ = ok (Ca.leaf ca ~now "192.0.2.1") in
  match
    X509.Validation.verify_chain
      ~ip:(Ipaddr.of_string_exn "192.0.2.1")
      ~host:None
      ~time:(fun () -> Some now)
      ~anchors:[ Ca.certificate ca ]
      [ cert ]
  with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "chain: %a" X509.Validation.pp_chain_error e

let pem_roundtrip () =
  let ca = ok (Ca.create ~now) in
  let cert, key = Ca.to_pem ca in
  let ca' = ok (Ca.of_pem ~cert ~key) in
  let leaf, _ = ok (Ca.leaf ca' ~now "api.example.com") in
  Alcotest.(check bool)
    "verifies with the original" true
    (Result.is_ok (verify ca ~at:now "api.example.com" leaf))

let stored () =
  let open Lwt.Syntax in
  Lwt_main.run
    ( Test_db.with_store @@ fun db ->
      let dek, _ = Keystile_crypto.Crypto.generate_key () in
      let* a = Ca.load_or_create db dek in
      let* b = Ca.load_or_create db dek in
      let a = ok a and b = ok b in
      Alcotest.(check string)
        "same CA" (Ca.certificate_pem a) (Ca.certificate_pem b);
      let other, _ = Keystile_crypto.Crypto.generate_key () in
      let+ c = Ca.load_or_create db other in
      Alcotest.(check bool) "wrong data key" true (Result.is_error c) )

let () =
  Keystile_crypto.Crypto.init_rng ();
  Alcotest.run "keystile.ca"
    [
      ( "ca",
        [
          Alcotest.test_case "leaf verifies" `Quick leaf_verifies;
          Alcotest.test_case "other CA rejects" `Quick other_ca_rejects;
          Alcotest.test_case "cache and renewal" `Quick cache;
          Alcotest.test_case "IP address" `Quick ip_leaf;
          Alcotest.test_case "PEM" `Quick pem_roundtrip;
          Alcotest.test_case "stored sealed" `Quick stored;
        ] );
    ]
