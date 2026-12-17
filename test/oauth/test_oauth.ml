(* Refreshing at a token endpoint: the fake one, over TLS on loopback. *)

open Lwt.Syntax
module Oauth = Keystile_oauth.Oauth
module Ca = Keystile_ca.Ca
module Fake = Fake_token_endpoint

let test name f = Alcotest_lwt.test_case name `Quick (fun _ () -> f ())
let sync name f = Alcotest_lwt.test_case_sync name `Quick f

(* The endpoint's CA, trusted by the client. *)
let ca = lazy (Result.get_ok (Ca.create ~now:(Ptime_clock.now ())))

let tls () =
  let cert, key =
    Result.get_ok
      (Ca.leaf (Lazy.force ca) ~now:(Ptime_clock.now ()) "localhost")
  in
  Result.get_ok (Tls.Config.server ~certificates:(`Single ([ cert ], key)) ())

let trusted () =
  X509.Authenticator.chain_of_trust
    ~time:(fun () -> Some (Ptime_clock.now ()))
    [ Ca.certificate (Lazy.force ca) ]

let http ?timeout ?(allow_address = fun _ -> true) () =
  Oauth.http ?timeout ~authenticator:(trusted ()) ~allow_address ()

let endpoint () = Fake.start ~tls:(tls ()) ~refresh_token:"refresh-0" ()

let client ?(token_auth = `None) ?client_secret ?scopes (e : Fake.t) =
  {
    Oauth.token_url = Uri.of_string e.url;
    client_id = "client-1";
    token_auth;
    client_secret;
    scopes;
  }

let tokens = function
  | Ok (t : Oauth.tokens) -> t
  | Error f -> Alcotest.failf "refresh failed: %s" (Oauth.failure_code f)

let failure = function
  | Ok _ -> Alcotest.fail "refreshed"
  | Error (Oauth.Rejected s) -> `Rejected s
  | Error (Oauth.Unavailable s) -> `Unavailable s

let failure_t =
  Alcotest.testable
    (fun ppf -> function
      | `Rejected s -> Fmt.pf ppf "Rejected %S" s
      | `Unavailable s -> Fmt.pf ppf "Unavailable %S" s)
    ( = )

(* What is logged when TLS with an endpoint that has this certificate
   fails. *)
let tls_failure_log chain =
  let logged = ref [] in
  let before = Logs.reporter () in
  Logs.set_reporter
    {
      Logs.report =
        (fun _ _ ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf
                (fun s ->
                  logged := s :: !logged;
                  over ();
                  k ())
                fmt));
    };
  let p = Tls_peers.serve chain in
  let* e = Fake.start ~tls:p.tls ~refresh_token:"refresh-0" () in
  let authenticator =
    X509.Authenticator.chain_of_trust
      ~time:(fun () -> Some (Ptime_clock.now ()))
      [ p.trusted ]
  in
  let+ r =
    Lwt.finalize
      (fun () ->
        Oauth.refresh
          (Oauth.http ~authenticator ~allow_address:(fun _ -> true) ())
          (client ~token_auth:`Post ~client_secret:"the-client-secret" e)
          ~refresh_token:"refresh-0")
      (fun () ->
        Logs.set_reporter before;
        Lwt.return_unit)
  in
  Alcotest.check failure_t "failed" (`Unavailable "request_failed") (failure r);
  !logged

let form (e : Fake.t) =
  match e.requests with
  | (_, form) :: _ -> form
  | [] -> Alcotest.fail "no request"

let header (e : Fake.t) k =
  match e.requests with
  | (headers, _) :: _ -> List.assoc_opt k headers
  | [] -> Alcotest.fail "no request"

let opt = Alcotest.(option string)

let refreshing =
  [
    test "a rotating endpoint gives a new refresh token" (fun () ->
        let* e = endpoint () in
        let* r =
          Oauth.refresh (http ()) (client e) ~refresh_token:"refresh-0"
        in
        let t = tokens r in
        Alcotest.(check string) "access" "access-1" t.access_token;
        Alcotest.check opt "refresh" (Some "refresh-1") t.refresh_token;
        Alcotest.(check (option int)) "expires" (Some 3600) t.expires_in;
        Alcotest.check opt "grant" (Some "refresh_token")
          (List.assoc_opt "grant_type" (form e));
        Alcotest.check opt "client" (Some "client-1")
          (List.assoc_opt "client_id" (form e));
        Alcotest.check opt "no scope" None (List.assoc_opt "scope" (form e));
        let+ r =
          Oauth.refresh (http ()) (client e) ~refresh_token:"refresh-0"
        in
        Alcotest.check failure_t "the old one is gone"
          (`Rejected "HTTP 400 invalid_grant") (failure r));
    test "an endpoint that keeps the refresh token" (fun () ->
        let* e = endpoint () in
        e.rotate <- false;
        e.expires_in <- None;
        let+ r =
          Oauth.refresh (http ()) (client e) ~refresh_token:"refresh-0"
        in
        let t = tokens r in
        Alcotest.check opt "no refresh" None t.refresh_token;
        Alcotest.(check (option int)) "no expiry" None t.expires_in);
    test "client authentication and scope" (fun () ->
        let* e = endpoint () in
        e.rotate <- false;
        let* r =
          Oauth.refresh (http ())
            (client ~token_auth:`Basic ~client_secret:"s:cret" ~scopes:"a b" e)
            ~refresh_token:"refresh-0"
        in
        ignore (tokens r);
        Alcotest.check opt "basic"
          (Some ("Basic " ^ Base64.encode_string "client-1:s%3Acret"))
          (header e "authorization");
        Alcotest.check opt "no secret in the form" None
          (List.assoc_opt "client_secret" (form e));
        Alcotest.check opt "scope" (Some "a b")
          (List.assoc_opt "scope" (form e));
        let+ r =
          Oauth.refresh (http ())
            (client ~token_auth:`Post ~client_secret:"s:cret" e)
            ~refresh_token:"refresh-0"
        in
        ignore (tokens r);
        Alcotest.check opt "no header" None (header e "authorization");
        Alcotest.check opt "secret in the form" (Some "s:cret")
          (List.assoc_opt "client_secret" (form e)));
  ]

let failing =
  let case name answer expected =
    test name (fun () ->
        let* e = endpoint () in
        e.answer <- answer;
        let+ r =
          Oauth.refresh (http ()) (client e) ~refresh_token:"refresh-0"
        in
        Alcotest.check failure_t name expected (failure r))
  in
  [
    case "4xx is rejected"
      (Error (400, "invalid_grant"))
      (`Rejected "HTTP 400 invalid_grant");
    case "an unknown code is other"
      (Error (401, "token refresh-0 is bad"))
      (`Rejected "HTTP 401 other");
    case "5xx may work later"
      (Error (503, "server_error"))
      (`Unavailable "HTTP 503 other");
    case "429 may work later"
      (Error (429, "slow_down"))
      (`Unavailable "HTTP 429 other");
    case "408 may work later" (Error (408, "x")) (`Unavailable "HTTP 408 other");
    case "200 without an access token"
      (Error (200, "x"))
      (`Rejected "invalid_response");
    test "a head without end is cut short" (fun () ->
        let one answer =
          let* e = endpoint () in
          e.answer <- answer;
          let+ r =
            Oauth.refresh (http ~timeout:5. ()) (client e)
              ~refresh_token:"refresh-0"
          in
          Alcotest.check failure_t "cut" (`Unavailable "request_failed")
            (failure r)
        in
        let* () = one Endless_headers in
        one Endless_status);
    test "a token of another type is rejected" (fun () ->
        let* e = endpoint () in
        let raw token_type =
          e.answer <-
            Raw
              ( 200,
                Printf.sprintf {|{"access_token":"a"%s,"expires_in":3600.0}|}
                  (match token_type with
                  | Some t -> Printf.sprintf {|,"token_type":"%s"|} t
                  | None -> "") );
          Oauth.refresh (http ()) (client e) ~refresh_token:"refresh-0"
        in
        let* r = raw (Some "DPoP") in
        Alcotest.check failure_t "DPoP" (`Rejected "invalid_response")
          (failure r);
        let* r = raw (Some "bearer") in
        Alcotest.(check (option int))
          "bearer, and 3600.0 is 3600" (Some 3600) (tokens r).expires_in;
        let+ r = raw None in
        Alcotest.(check string) "not said" "a" (tokens r).access_token);
    test "what the endpoint echoes is not kept" (fun () ->
        let* e = endpoint () in
        e.answer <- Echo 400;
        let+ r =
          Oauth.refresh (http ())
            (client ~token_auth:`Post ~client_secret:"the-client-secret" e)
            ~refresh_token:"refresh-0"
        in
        match r with
        | Ok _ -> Alcotest.fail "refreshed"
        | Error f ->
            let code = Oauth.failure_code f in
            Alcotest.(check string) "code" "HTTP 400 invalid_grant" code);
    test "a slow endpoint times out" (fun () ->
        let* e = endpoint () in
        e.delay <- 2.;
        let+ r =
          Oauth.refresh (http ~timeout:0.3 ()) (client e)
            ~refresh_token:"refresh-0"
        in
        Alcotest.check failure_t "timeout" (`Unavailable "timeout") (failure r));
    test "an address that is not allowed is not connected to" (fun () ->
        let* e = endpoint () in
        let+ r =
          Oauth.refresh
            (http ~allow_address:(fun _ -> false) ())
            (client e) ~refresh_token:"refresh-0"
        in
        Alcotest.check failure_t "refused" (`Rejected "forbidden_address")
          (failure r);
        Alcotest.(check int) "no request" 0 (List.length e.requests));
    test "an untrusted certificate" (fun () ->
        let* e = endpoint () in
        let none =
          X509.Authenticator.chain_of_trust ~time:(fun () -> None) []
        in
        let+ r =
          Oauth.refresh
            (Oauth.http ~authenticator:none ~allow_address:(fun _ -> true) ())
            (client e) ~refresh_token:"refresh-0"
        in
        Alcotest.check failure_t "failed" (`Unavailable "request_failed")
          (failure r);
        Alcotest.(check int) "no request" 0 (List.length e.requests));
    test "why TLS failed is logged" (fun () ->
        let+ logged =
          tls_failure_log Tls_peers.(chain ~leaf:(`Rsa 1024) "localhost")
        in
        Alcotest.(check (list string))
          "logged"
          [
            "token endpoint: TLS with localhost failed: authentication \
             failure: the RSA key of the certificate \"/CN=localhost\" is 1024 \
             bits, and keystile needs 2048 at least";
          ]
          logged);
    test "a certificate for another host cannot forge lines of the log"
      (fun () ->
        let+ logged =
          tls_failure_log Tls_peers.(chain ~subject:forged_subject "other.test")
        in
        Alcotest.(check int) "one entry" 1 (List.length logged);
        List.iter Tls_peers.check_one_line logged);
    test "a certificate with a short key cannot either" (fun () ->
        let+ logged =
          tls_failure_log
            Tls_peers.(
              chain ~leaf:(`Rsa 1024) ~subject:forged_subject "localhost")
        in
        Alcotest.(check int) "one entry" 1 (List.length logged);
        List.iter Tls_peers.check_one_line logged);
    test "plain HTTP is not sent" (fun () ->
        let* e = endpoint () in
        let c = client e in
        let c =
          { c with token_url = Uri.with_scheme c.token_url (Some "http") }
        in
        let+ r = Oauth.refresh (http ()) c ~refresh_token:"refresh-0" in
        Alcotest.check failure_t "failed" (`Unavailable "request_failed")
          (failure r);
        Alcotest.(check int) "no request" 0 (List.length e.requests));
  ]

let checks =
  [
    sync "token URLs" (fun () ->
        let ok s =
          Alcotest.(check bool) s true (Result.is_ok (Oauth.check_token_url s))
        in
        let bad s =
          Alcotest.(check bool)
            s true
            (Result.is_error (Oauth.check_token_url s))
        in
        ok "https://auth.example.com/oauth/token";
        ok "https://auth.example.com:8443/token?x=1";
        bad "http://auth.example.com/token";
        bad "https://user:pw@auth.example.com/token";
        bad "https://auth.example.com/token#f";
        bad "https:///token";
        bad "/token";
        bad "ftp://auth.example.com/token");
    sync "client authentication needs a secret, or none" (fun () ->
        let ok token_auth client_secret =
          Result.is_ok (Oauth.check_client ~token_auth ~client_secret)
        in
        Alcotest.(check bool) "none" true (ok `None None);
        Alcotest.(check bool) "none with a secret" false (ok `None (Some "s"));
        Alcotest.(check bool) "basic" true (ok `Basic (Some "s"));
        Alcotest.(check bool) "post without" false (ok `Post None));
    sync "token_auth names" (fun () ->
        List.iter
          (fun a ->
            Alcotest.(check bool)
              "round trip" true
              (Oauth.token_auth_of_string (Oauth.string_of_token_auth a) = Ok a))
          [ `None; `Basic; `Post ];
        Alcotest.(check bool)
          "other" true
          (Result.is_error (Oauth.token_auth_of_string "client_secret_jwt")));
  ]

(* RFC 7636, appendix B. *)
let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
let redirect_uri = Uri.of_string "https://keystile.example/oauth/callback"

let connecting =
  [
    sync "the authorization URL" (fun () ->
        let c =
          {
            Oauth.token_url = Uri.of_string "https://auth.example.com/token";
            client_id = "client-1";
            token_auth = `None;
            client_secret = None;
            scopes = Some "read write";
          }
        in
        let authorize_url =
          Result.get_ok
            (Oauth.check_authorize_url
               "https://auth.example.com/authorize?access_type=offline&state=x&client_id=other")
        in
        let u =
          Oauth.authorization_url ~authorize_url c ~redirect_uri ~state:"s-1"
            ~verifier
        in
        let q k = Uri.get_query_param' u k in
        let qs = Alcotest.(option (list string)) in
        Alcotest.check qs "kept" (Some [ "offline" ]) (q "access_type");
        Alcotest.check qs "client, once" (Some [ "client-1" ]) (q "client_id");
        Alcotest.check qs "state, once" (Some [ "s-1" ]) (q "state");
        Alcotest.check qs "code" (Some [ "code" ]) (q "response_type");
        Alcotest.check qs "scope" (Some [ "read write" ]) (q "scope");
        Alcotest.check qs "redirect"
          (Some [ Uri.to_string redirect_uri ])
          (q "redirect_uri");
        Alcotest.check qs "challenge" (Some [ challenge ]) (q "code_challenge");
        Alcotest.check qs "S256" (Some [ "S256" ]) (q "code_challenge_method");
        Alcotest.(check string) "path" "/authorize" (Uri.path u);
        List.iter
          (fun s ->
            Alcotest.(check bool)
              s true
              (Result.is_error (Oauth.check_authorize_url s)))
          [
            "http://auth.example.com/authorize";
            "https://auth.example.com/authorize#f";
            "javascript:alert(1)";
          ]);
    test "a code is exchanged with its verifier" (fun () ->
        let* e = endpoint () in
        e.code <- Some ("code-1", challenge);
        let* r =
          Oauth.exchange_code (http ()) (client e) ~code:"code-1" ~redirect_uri
            ~verifier
        in
        let t = tokens r in
        Alcotest.(check string) "access" "access-1" t.access_token;
        Alcotest.check opt "refresh" (Some "refresh-1") t.refresh_token;
        let f = form e in
        Alcotest.check opt "grant" (Some "authorization_code")
          (List.assoc_opt "grant_type" f);
        Alcotest.check opt "redirect"
          (Some (Uri.to_string redirect_uri))
          (List.assoc_opt "redirect_uri" f);
        Alcotest.check opt "client" (Some "client-1")
          (List.assoc_opt "client_id" f);
        (* Once only, and only with the verifier. *)
        e.code <- Some ("code-2", challenge);
        let* r =
          Oauth.exchange_code (http ()) (client e) ~code:"code-2" ~redirect_uri
            ~verifier:"another verifier"
        in
        Alcotest.check failure_t "wrong verifier"
          (`Rejected "HTTP 400 invalid_grant") (failure r);
        let+ r =
          Oauth.exchange_code (http ()) (client e) ~code:"code-1" ~redirect_uri
            ~verifier
        in
        Alcotest.check failure_t "used" (`Rejected "HTTP 400 invalid_grant")
          (failure r));
  ]

let () =
  Keystile_crypto.Crypto.init_rng ();
  Lwt_main.run
    (Alcotest_lwt.run "oauth"
       [
         ("refreshing", refreshing);
         ("failing", failing);
         ("checks", checks);
         ("connecting", connecting);
       ])
