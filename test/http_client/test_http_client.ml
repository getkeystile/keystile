(* The HTTP client's TLS, against a fake token endpoint on loopback. *)

open Lwt.Syntax
module Http_client = Keystile_http_client.Http_client
module Fake = Fake_token_endpoint
module Client_tls = Keystile_http_client.Client_tls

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

(* A server may close right after its alert, or without one. The client's own
   answer then fails, and Tls_lwt gives that error (EPIPE) and not the alert. *)
let closed_tests =
  [
    Alcotest_lwt.test_case "the server closes during the handshake" `Quick
      (fun _ () ->
        let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
        let* () =
          Lwt_unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, 0))
        in
        Lwt_unix.listen fd 1;
        let port =
          match Lwt_unix.getsockname fd with
          | Unix.ADDR_INET (_, p) -> p
          | Unix.ADDR_UNIX _ -> assert false
        in
        Lwt.async (fun () ->
            let* client, _ = Lwt_unix.accept fd in
            let* () = Lwt_unix.close client in
            Lwt_unix.close fd);
        let authenticator =
          X509.Authenticator.chain_of_trust ~time:(fun () -> None) []
        in
        Lwt.catch
          (fun () ->
            let+ _ =
              Http_client.request ~authenticator ~headers:[] "GET"
                (Uri.of_string (Printf.sprintf "https://127.0.0.1:%d/" port))
                None
            in
            Alcotest.fail "connected")
          (fun e ->
            let m = Printexc.to_string e in
            if
              not
                (contains
                   ~sub:"the server closed the connection during the handshake"
                   m)
            then Alcotest.fail m;
            Lwt.return_unit));
  ]

(* Which of the two the test above takes depends on which comes first, the
   server's alert or its close. These take the alert without a connection. *)
let alert_tests =
  let message a =
    match Client_tls.failure (Tls_lwt.Tls_alert a) with
    | Some m -> m
    | None -> Alcotest.fail "no message"
  in
  [
    Alcotest_lwt.test_case_sync
      "a handshake_failure alert names the cipher suites" `Quick (fun () ->
        let m = message Tls.Packet.HANDSHAKE_FAILURE in
        List.iter
          (fun sub ->
            if not (contains ~sub m) then
              Alcotest.failf "%S does not say %S" m sub)
          [
            Tls.Packet.alert_type_to_string Tls.Packet.HANDSHAKE_FAILURE;
            "no cipher suite in common";
            "TLS 1.3";
            "ECDHE";
          ]);
    Alcotest_lwt.test_case_sync "another alert does not" `Quick (fun () ->
        let m = message Tls.Packet.BAD_CERTIFICATE in
        if
          not
            (contains
               ~sub:(Tls.Packet.alert_type_to_string Tls.Packet.BAD_CERTIFICATE)
               m)
        then Alcotest.failf "%S does not name the alert" m;
        if contains ~sub:"cipher suite" m then
          Alcotest.failf "%S speaks of cipher suites" m);
  ]

let () =
  Keystile_crypto.Crypto.init_rng ();
  Lwt_main.run
    (Alcotest_lwt.run "http client"
       [ ("TLS", tls_tests @ closed_tests); ("alerts", alert_tests) ])
