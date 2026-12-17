(* The HTTP client's TLS, against a fake token endpoint on loopback. *)

open Lwt.Syntax
module Http_client = Keystile_http_client.Http_client
module Fake = Fake_token_endpoint

let contains ~sub s =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

let tls_tests =
  List.map
    (fun (name, peer, expected) ->
      Alcotest_lwt.test_case name `Quick (fun _ () ->
          let (p : Tls_peers.peer) = peer () in
          let* e = Fake.start ~tls:p.tls ~refresh_token:"refresh-0" () in
          let authenticator =
            X509.Authenticator.chain_of_trust
              ~time:(fun () -> Some (Ptime_clock.now ()))
              [ p.trusted ]
          in
          let+ result =
            Lwt.catch
              (fun () ->
                let+ status, _ =
                  Http_client.request ~authenticator ~headers:[] "POST"
                    (Uri.of_string e.url)
                    (Some (Http_client.form [ ("grant_type", "x") ]))
                in
                Ok status)
              (fun e -> Lwt.return (Error (Printexc.to_string e)))
          in
          match (expected, result) with
          | `Accepted, Ok _ ->
              Alcotest.(check int) "sent" 1 (List.length e.requests)
          | `Accepted, Error m -> Alcotest.failf "refused: %s" m
          | `Refused _, Ok status -> Alcotest.failf "connected: %d" status
          | `Refused why, Error m ->
              if not (contains ~sub:why m) then
                Alcotest.failf "%S does not say %S" m why;
              Alcotest.(check int) "nothing sent" 0 (List.length e.requests)))
    (Tls_peers.cases ~host:"localhost")

let () =
  Keystile_crypto.Crypto.init_rng ();
  Lwt_main.run (Alcotest_lwt.run "http client" [ ("TLS", tls_tests) ])
