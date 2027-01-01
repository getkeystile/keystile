(* The OIDC client against a provider faked in the test: discovery, keys and
   the token endpoint answer from here, and nothing leaves the process. *)

open Lwt.Syntax
module Oidc = Keystile_oidc.Oidc
module Crypto = Keystile_crypto.Crypto
module Rsa = Mirage_crypto_pk.Rsa
module Ec = Mirage_crypto_ec.P256.Dsa

let () = Crypto.init_rng ()
let issuer = "https://idp.example"
let client_id = "keystile"
let redirect_uri = "https://keystile.example/oidc/callback"
let b64 = Crypto.base64url
let sha256 s = Digestif.SHA256.(to_raw_string (digest_string s))
let json j = Yojson.Safe.to_string j

(* Keys *)

let rsa_key = lazy (Rsa.generate ~bits:2048 ())
let rsa_key2 = lazy (Rsa.generate ~bits:2048 ())
let ec_key = lazy (fst (Ec.generate ()))
let z = Mirage_crypto_pk.Z_extra.to_octets_be

let rsa_jwk ?(kid = "rsa1") ?alg ?use priv =
  let pub = Rsa.pub_of_priv priv in
  `Assoc
    ([
       ("kty", `String "RSA");
       ("kid", `String kid);
       ("n", `String (b64 (z pub.n)));
       ("e", `String (b64 (z pub.e)));
     ]
    @ (match alg with Some a -> [ ("alg", `String a) ] | None -> [])
    @ match use with Some u -> [ ("use", `String u) ] | None -> [])

let ec_jwk ?(kid = "ec1") ?(crv = "P-256") priv =
  let pub = Ec.pub_to_octets (Ec.pub_of_priv priv) in
  `Assoc
    [
      ("kty", `String "EC");
      ("kid", `String kid);
      ("crv", `String crv);
      ("x", `String (b64 (String.sub pub 1 32)));
      ("y", `String (b64 (String.sub pub 33 32)));
    ]

let jwks keys = json (`Assoc [ ("keys", `List keys) ])

let default_jwks () =
  jwks [ rsa_jwk ~use:"sig" (Lazy.force rsa_key); ec_jwk (Lazy.force ec_key) ]

let keys () = Result.get_ok (Oidc.jwks_of_json (default_jwks ()))

(* Tokens *)

let now = Ptime_clock.now ()
let secs t = int_of_float (Ptime.to_float_s t)

let claims ?(iss = issuer) ?(aud = `String client_id) ?azp ?(sub = "alice")
    ?(exp = secs now + 300) ?(iat = secs now) ~nonce () =
  `Assoc
    ([
       ("iss", `String iss);
       ("sub", `String sub);
       ("aud", aud);
       ("exp", `Int exp);
       ("iat", `Int iat);
       ("nonce", `String nonce);
       ("email", `String "alice@example.com");
     ]
    @ match azp with Some a -> [ ("azp", `String a) ] | None -> [])

let signing_input header payload = b64 (json header) ^ "." ^ b64 (json payload)

let rs256 ?(kid = "rsa1") ?(key = Lazy.force rsa_key) payload =
  let header = `Assoc [ ("alg", `String "RS256"); ("kid", `String kid) ] in
  let input = signing_input header payload in
  input ^ "." ^ b64 (Rsa.PKCS1.sign ~hash:`SHA256 ~key (`Message input))

let es256 ?(kid = "ec1") payload =
  let header = `Assoc [ ("alg", `String "ES256"); ("kid", `String kid) ] in
  let input = signing_input header payload in
  let r, s = Ec.sign ~key:(Lazy.force ec_key) (sha256 input) in
  input ^ "." ^ b64 (r ^ s)

let segments t = Array.of_list (String.split_on_char '.' t)

let verify ?(keys = keys ()) ?(nonce = "n1") token =
  Oidc.verify_id_token ~keys ~issuer ~client_id ~nonce ~now token

let token_error =
  Alcotest.testable
    (fun ppf e -> Format.pp_print_string ppf (Oidc.error_message (`Token e)))
    ( = )

let check_rejected what expected r =
  match r with
  | Ok _ -> Alcotest.failf "%s: accepted" what
  | Error e -> Alcotest.check token_error what expected e

let check_ok what r =
  match r with
  | Ok (c : Oidc.claims) -> Alcotest.(check string) what "alice" c.sub
  | Error e -> Alcotest.failf "%s: %s" what (Oidc.error_message (`Token e))

(* The fake provider *)

let discovery ?(issuer = issuer) ?(extra = []) () =
  json
    (`Assoc
       ([
          ("issuer", `String issuer);
          ("authorization_endpoint", `String (issuer ^ "/authorize"));
          ("token_endpoint", `String (issuer ^ "/token"));
          ("jwks_uri", `String (issuer ^ "/jwks"));
        ]
       @ extra))

type idp = {
  mutable discovery : string option;
  mutable jwks : string;
  mutable jwks_fetches : int;
  mutable token_reply : nonce:string -> int * string;
  mutable last_headers : (string * string) list;
  mutable last_params : (string * string) list;
  mutable last_nonce : string;
}

let id_token_reply tok = (200, json (`Assoc [ ("id_token", `String tok) ]))

let fake_idp () =
  let idp =
    {
      discovery = Some (discovery ());
      jwks = default_jwks ();
      jwks_fetches = 0;
      token_reply = (fun ~nonce -> id_token_reply (rs256 (claims ~nonce ())));
      last_headers = [];
      last_params = [];
      last_nonce = "";
    }
  in
  let get uri =
    match Uri.path uri with
    | "/.well-known/openid-configuration" -> (
        match idp.discovery with
        | Some d -> Lwt.return (200, d)
        | None -> Lwt.return (503, ""))
    | "/jwks" ->
        idp.jwks_fetches <- idp.jwks_fetches + 1;
        Lwt.return (200, idp.jwks)
    | _ -> Lwt.return (404, "")
  in
  let post_form uri ~headers params =
    Alcotest.(check string) "token endpoint" "/token" (Uri.path uri);
    idp.last_headers <- headers;
    idp.last_params <- params;
    Lwt.return (idp.token_reply ~nonce:idp.last_nonce)
  in
  (idp, { Oidc.get; post_form })

let client ?secret ?(discovery = discovery ()) ?max_flows () =
  let idp, http = fake_idp () in
  idp.discovery <- Some discovery;
  let t =
    Oidc.create ?max_flows
      { issuer; client_id; client_secret = secret; redirect_uri }
      http
  in
  (idp, t)

(* Starts a flow; the fake provider learns its nonce, as a real one would
   from the authorization request. *)
let begin_flow ?(now = now) idp t data =
  let+ r = Oidc.start t ~now data in
  match r with
  | Error _ -> Alcotest.fail "start failed"
  | Ok (key, uri) ->
      let q k = Option.get (Uri.get_query_param uri k) in
      idp.last_nonce <- q "nonce";
      (key, uri, q "state")

let finish ?(now = now) t key query = Oidc.finish t ~now ~flow:(Some key) query

(* Finishes a flow begun with {!begin_flow}, not necessarily the last one. *)
let finish_flow idp t (key, uri, state) =
  idp.last_nonce <- Option.get (Uri.get_query_param uri "nonce");
  finish t key [ ("state", state); ("code", "c0de") ]

let error =
  Alcotest.testable
    (fun ppf e -> Format.pp_print_string ppf (Oidc.error_message e))
    ( = )

let check_error what expected r =
  match r with
  | Ok _ -> Alcotest.failf "%s: accepted" what
  | Error e -> Alcotest.check error what expected e

let check_login what r =
  match r with
  | Ok ((id : Oidc.identity), data) ->
      Alcotest.(check string) (what ^ " subject") "alice" id.subject;
      Alcotest.(check string) (what ^ " issuer") issuer id.issuer;
      data
  | Error e -> Alcotest.failf "%s: %s" what (Oidc.error_message e)

let test name f = Alcotest_lwt.test_case name `Quick (fun _ () -> f ())
let sync name f = Alcotest_lwt.test_case_sync name `Quick f

(* A login that goes through, with what the token endpoint got. *)
let log_in ?secret ?discovery () =
  let idp, t = client ?secret ?discovery () in
  let* key, uri, state = begin_flow idp t "data" in
  let+ r = finish t key [ ("state", state); ("code", "c0de") ] in
  Alcotest.(check string) "data" "data" (check_login "login" r);
  (idp, uri)

let discovery_tests =
  [
    sync "a discovery document is read and checked" (fun () ->
        let p = Result.get_ok (Oidc.provider_of_json ~issuer (discovery ())) in
        Alcotest.(check string)
          "token" "https://idp.example/token"
          (Uri.to_string p.token_endpoint);
        Alcotest.(check bool) "basic" true (p.token_auth = `Basic);
        let only_post =
          discovery
            ~extra:
              [
                ( "token_endpoint_auth_methods_supported",
                  `List [ `String "client_secret_post" ] );
              ]
            ()
        in
        Alcotest.(check bool)
          "post" true
          ((Result.get_ok (Oidc.provider_of_json ~issuer only_post)).token_auth
         = `Post);
        let refused what body =
          match Oidc.provider_of_json ~issuer body with
          | Ok _ -> Alcotest.failf "%s: accepted" what
          | Error _ -> ()
        in
        refused "another issuer" (discovery ~issuer:"https://evil.example" ());
        refused "a trailing slash" (discovery ~issuer:"https://idp.example/" ());
        refused "plain HTTP"
          (json
             (`Assoc
                [
                  ("issuer", `String issuer);
                  ("authorization_endpoint", `String "http://idp.example/a");
                  ("token_endpoint", `String "https://idp.example/token");
                  ("jwks_uri", `String "https://idp.example/jwks");
                ]));
        refused "no token endpoint"
          (json
             (`Assoc
                [
                  ("issuer", `String issuer);
                  ("authorization_endpoint", `String "https://idp.example/a");
                  ("jwks_uri", `String "https://idp.example/jwks");
                ]));
        refused "not JSON" "<html>");
    sync "plain HTTP only to loopback" (fun () ->
        List.iter
          (fun (u, ok) ->
            Alcotest.(check bool) u ok (Oidc.secure_uri (Uri.of_string u)))
          [
            ("https://idp.example/", true);
            ("http://127.0.0.1:9000/", true);
            ("http://localhost/x", true);
            ("http://[::1]:80/", true);
            ("http://idp.example/", false);
            ("http://127.0.0.1.evil.example/", false);
            ("ftp://idp.example/", false);
            ("https:///x", false);
          ];
        Alcotest.(check string)
          "discovery" "https://idp.example/a/.well-known/openid-configuration"
          (Uri.to_string (Oidc.discovery_uri "https://idp.example/a/")));
    sync "only RSA of 2048 bits and P-256 signing keys are kept" (fun () ->
        let small = Rsa.generate ~bits:1024 () in
        let keys =
          Result.get_ok
            (Oidc.jwks_of_json
               (jwks
                  [
                    rsa_jwk ~kid:"small" small;
                    rsa_jwk ~kid:"enc" ~use:"enc" (Lazy.force rsa_key);
                    ec_jwk ~kid:"p384" ~crv:"P-384" (Lazy.force ec_key);
                    `Assoc [ ("kty", `String "oct"); ("k", `String "c2VjcmV0") ];
                    rsa_jwk (Lazy.force rsa_key);
                  ]))
        in
        Alcotest.(check int) "kept" 1 (List.length keys);
        let tok kid = rs256 ~kid ~key:small (claims ~nonce:"n1" ()) in
        check_rejected "small key" `Unknown_key (verify ~keys (tok "small")));
    sync "an EC key with coordinates of the wrong length is dropped" (fun () ->
        (* 31 and 33 bytes make the same 65 bytes as the real key. *)
        let pub = Ec.pub_to_octets (Ec.pub_of_priv (Lazy.force ec_key)) in
        let shifted =
          `Assoc
            [
              ("kty", `String "EC");
              ("kid", `String "ec1");
              ("crv", `String "P-256");
              ("x", `String (b64 (String.sub pub 1 31)));
              ("y", `String (b64 (String.sub pub 32 33)));
            ]
        in
        let keys = Result.get_ok (Oidc.jwks_of_json (jwks [ shifted ])) in
        Alcotest.(check int) "kept" 0 (List.length keys));
  ]

let token_tests =
  [
    sync "RS256 and ES256 tokens are accepted" (fun () ->
        check_ok "RS256" (verify (rs256 (claims ~nonce:"n1" ())));
        check_ok "ES256" (verify (es256 (claims ~nonce:"n1" ())));
        let keys =
          Result.get_ok
            (Oidc.jwks_of_json (jwks [ rsa_jwk (Lazy.force rsa_key) ]))
        in
        let no_kid =
          let header = `Assoc [ ("alg", `String "RS256") ] in
          let input = signing_input header (claims ~nonce:"n1" ()) in
          input ^ "."
          ^ b64
              (Rsa.PKCS1.sign ~hash:`SHA256 ~key:(Lazy.force rsa_key)
                 (`Message input))
        in
        check_ok "without kid" (verify ~keys no_kid));
    sync "a crit header is refused, even when signed" (fun () ->
        let header =
          `Assoc
            [
              ("alg", `String "RS256");
              ("kid", `String "rsa1");
              ("crit", `List [ `String "exp" ]);
            ]
        in
        let input = signing_input header (claims ~nonce:"n1" ()) in
        let tok =
          input ^ "."
          ^ b64
              (Rsa.PKCS1.sign ~hash:`SHA256 ~key:(Lazy.force rsa_key)
                 (`Message input))
        in
        match verify tok with
        | Error (`Malformed _) -> ()
        | Ok _ -> Alcotest.fail "accepted"
        | Error e -> Alcotest.fail (Oidc.error_message (`Token e)));
    sync "a wrong signature is refused" (fun () ->
        let t = segments (rs256 (claims ~nonce:"n1" ())) in
        let s =
          Bytes.of_string
            (Result.get_ok
               (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet
                  t.(2)))
        in
        Bytes.set s 10 (Char.chr (Char.code (Bytes.get s 10) lxor 1));
        let flipped = t.(0) ^ "." ^ t.(1) ^ "." ^ b64 (Bytes.to_string s) in
        check_rejected "flipped RS256" `Signature (verify flipped);
        let e = segments (es256 (claims ~nonce:"n1" ())) in
        let other = segments (es256 (claims ~sub:"bob" ~nonce:"n1" ())) in
        check_rejected "ES256 of another token" `Signature
          (verify (e.(0) ^ "." ^ e.(1) ^ "." ^ other.(2)));
        let foreign =
          rs256 ~key:(Lazy.force rsa_key2) (claims ~nonce:"n1" ())
        in
        check_rejected "another key" `Signature (verify foreign);
        check_rejected "empty signature" `Signature
          (verify (t.(0) ^ "." ^ t.(1) ^ ".")));
    sync "a payload moved onto another token's signature is refused" (fun () ->
        (* OSEC-2026-19: jose < 0.11.0 accepted this. *)
        let alice = segments (rs256 (claims ~nonce:"n1" ())) in
        let admin = segments (rs256 (claims ~sub:"admin" ~nonce:"n1" ())) in
        check_rejected "glued" `Signature
          (verify (alice.(0) ^ "." ^ admin.(1) ^ "." ^ alice.(2))));
    sync "alg none is refused" (fun () ->
        let payload = claims ~nonce:"n1" () in
        List.iter
          (fun (what, header, expected) ->
            let tok = signing_input header payload ^ "." in
            check_rejected what expected (verify tok))
          [
            ("none", `Assoc [ ("alg", `String "none") ], `Alg "none");
            ("None", `Assoc [ ("alg", `String "None") ], `Alg "None");
            ("missing", `Assoc [ ("typ", `String "JWT") ], `Alg "none");
          ];
        check_rejected "two segments" (`Malformed "not a signed JWT")
          (verify (signing_input (`Assoc [ ("alg", `String "none") ]) payload)));
    sync "HS256 with the public key as the secret is refused" (fun () ->
        let pub = Rsa.pub_of_priv (Lazy.force rsa_key) in
        List.iter
          (fun secret ->
            let header =
              `Assoc [ ("alg", `String "HS256"); ("kid", `String "rsa1") ]
            in
            let input = signing_input header (claims ~nonce:"n1" ()) in
            let mac =
              Digestif.SHA256.(to_raw_string (hmac_string ~key:secret input))
            in
            check_rejected "HS256" (`Alg "HS256")
              (verify (input ^ "." ^ b64 mac)))
          [ z pub.n; json (rsa_jwk (Lazy.force rsa_key)); default_jwks () ]);
    sync "an algorithm that does not fit the key is refused" (fun () ->
        (* An ES256 header naming the RSA key, and the other way round. *)
        let p = claims ~nonce:"n1" () in
        check_rejected "ES256 on RSA" `Key_mismatch
          (verify (es256 ~kid:"rsa1" p));
        check_rejected "RS256 on EC" `Key_mismatch (verify (rs256 ~kid:"ec1" p));
        let keys =
          Result.get_ok
            (Oidc.jwks_of_json
               (jwks [ rsa_jwk ~alg:"PS256" (Lazy.force rsa_key) ]))
        in
        check_rejected "the key's alg" `Key_mismatch (verify ~keys (rs256 p));
        check_rejected "RS384" (`Alg "RS384")
          (verify
             (let h =
                `Assoc [ ("alg", `String "RS384"); ("kid", `String "rsa1") ]
              in
              signing_input h p ^ ".AAAA")));
    sync "a key that is not in the set is refused" (fun () ->
        check_rejected "unknown kid" `Unknown_key
          (verify (rs256 ~kid:"other" (claims ~nonce:"n1" ()))));
    sync "the audience and the authorized party must be keystile" (fun () ->
        let v c = verify (rs256 c) in
        check_rejected "aud" `Audience
          (v (claims ~aud:(`String "other") ~nonce:"n1" ()));
        check_rejected "aud list" `Audience
          (v (claims ~aud:(`List [ `String "other" ]) ~nonce:"n1" ()));
        check_rejected "no aud" `Audience
          (v (`Assoc [ ("iss", `String issuer) ]));
        check_ok "aud in a list"
          (v (claims ~aud:(`List [ `String client_id ]) ~nonce:"n1" ()));
        let two = `List [ `String client_id; `String "other" ] in
        check_rejected "two audiences, no azp" `Azp
          (v (claims ~aud:two ~nonce:"n1" ()));
        check_rejected "azp of another" `Azp
          (v (claims ~aud:two ~azp:"other" ~nonce:"n1" ()));
        check_rejected "azp alone" `Azp (v (claims ~azp:"other" ~nonce:"n1" ()));
        check_ok "two audiences with azp"
          (v (claims ~aud:two ~azp:client_id ~nonce:"n1" ())));
    sync "the issuer must be the provider" (fun () ->
        check_rejected "iss" `Issuer
          (verify (rs256 (claims ~iss:"https://evil.example" ~nonce:"n1" ())));
        check_rejected "iss with a slash" `Issuer
          (verify (rs256 (claims ~iss:(issuer ^ "/") ~nonce:"n1" ()))));
    sync "an expired token is refused" (fun () ->
        let t = secs now in
        check_rejected "expired" `Expired
          (verify (rs256 (claims ~exp:(t - 61) ~iat:(t - 120) ~nonce:"n1" ())));
        check_ok "within the leeway"
          (verify (rs256 (claims ~exp:(t - 30) ~iat:(t - 120) ~nonce:"n1" ()))));
    sync "a token issued in the future or long ago is refused" (fun () ->
        let t = secs now in
        check_rejected "future" `Issued_in_future
          (verify (rs256 (claims ~iat:(t + 120) ~nonce:"n1" ())));
        check_rejected "old" `Too_old
          (verify
             (rs256 (claims ~iat:(t - 3600) ~exp:(t + 3600) ~nonce:"n1" ())));
        check_ok "a few seconds ahead"
          (verify (rs256 (claims ~iat:(t + 30) ~nonce:"n1" ()))));
    sync "the nonce must be the flow's" (fun () ->
        check_rejected "other nonce" `Nonce
          (verify ~nonce:"n2" (rs256 (claims ~nonce:"n1" ())));
        check_rejected "no nonce" `Nonce
          (verify
             (rs256
                (`Assoc
                   [
                     ("iss", `String issuer);
                     ("sub", `String "alice");
                     ("aud", `String client_id);
                     ("exp", `Int (secs now + 300));
                     ("iat", `Int (secs now));
                   ]))));
    sync "the PKCE challenge is S256" (fun () ->
        (* RFC 7636, appendix B. *)
        Alcotest.(check string)
          "challenge" "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
          (Oidc.pkce_challenge "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"));
  ]

let flow_tests =
  [
    test "a login with a client secret, sent with Basic" (fun () ->
        let+ idp, uri = log_in ~secret:"s3cret" () in
        let q k = Uri.get_query_param uri k in
        Alcotest.(check (option string))
          "response_type" (Some "code") (q "response_type");
        Alcotest.(check (option string))
          "scope" (Some "openid email") (q "scope");
        Alcotest.(check (option string))
          "method" (Some "S256")
          (q "code_challenge_method");
        Alcotest.(check (option string))
          "client_id" (Some client_id) (q "client_id");
        Alcotest.(check (option string))
          "basic"
          (Some ("Basic " ^ Base64.encode_string "keystile:s3cret"))
          (List.assoc_opt "Authorization" idp.last_headers);
        Alcotest.(check (option string))
          "no secret in the body" None
          (List.assoc_opt "client_secret" idp.last_params));
    test "a login with a client secret, sent in the body" (fun () ->
        let discovery =
          discovery
            ~extra:
              [
                ( "token_endpoint_auth_methods_supported",
                  `List [ `String "client_secret_post" ] );
              ]
            ()
        in
        let+ idp, _ = log_in ~secret:"s3cret" ~discovery () in
        Alcotest.(check (option string))
          "secret" (Some "s3cret")
          (List.assoc_opt "client_secret" idp.last_params);
        Alcotest.(check (option string))
          "no header" None
          (List.assoc_opt "Authorization" idp.last_headers));
    test "a login without a client secret, with ES256" (fun () ->
        let idp, t = client () in
        idp.token_reply <-
          (fun ~nonce -> id_token_reply (es256 (claims ~nonce ())));
        let* key, _, state = begin_flow idp t () in
        let+ r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_login "ES256" r;
        Alcotest.(check (option string))
          "client_id" (Some client_id)
          (List.assoc_opt "client_id" idp.last_params);
        Alcotest.(check (option string))
          "no header" None
          (List.assoc_opt "Authorization" idp.last_headers));
    test "the token endpoint gets the code, the verifier and the redirect URI"
      (fun () ->
        let+ idp, uri = log_in () in
        let p k = List.assoc_opt k idp.last_params in
        Alcotest.(check (option string))
          "grant" (Some "authorization_code") (p "grant_type");
        Alcotest.(check (option string)) "code" (Some "c0de") (p "code");
        Alcotest.(check (option string))
          "redirect_uri" (Some redirect_uri) (p "redirect_uri");
        Alcotest.(check (option string))
          "redirect_uri in the request" (Some redirect_uri)
          (Uri.get_query_param uri "redirect_uri");
        let verifier = Option.get (p "code_verifier") in
        Alcotest.(check bool)
          "verifier length" true
          (String.length verifier >= 43);
        Alcotest.(check (option string))
          "challenge"
          (Some (Oidc.pkce_challenge verifier))
          (Uri.get_query_param uri "code_challenge"));
    test "a state that does not match is refused" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        let* r = finish t key [ ("state", "x" ^ state); ("code", "c0de") ] in
        check_error "state" `State r;
        Alcotest.(check (list (pair string string)))
          "no exchange" [] idp.last_params;
        let+ r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_error "used up" `No_flow r);
    test "a flow from another browser is refused" (fun () ->
        let idp, t = client () in
        let* _key, _, state = begin_flow idp t () in
        let* r =
          Oidc.finish t ~now ~flow:None [ ("state", state); ("code", "c") ]
        in
        check_error "no cookie" `No_flow r;
        let* other, _, _ = begin_flow idp t () in
        let+ r = finish t other [ ("state", state); ("code", "c") ] in
        check_error "another flow's state" `State r);
    test "an expired flow is refused" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        let later =
          Option.get
            (Ptime.add_span now (Ptime.Span.of_int_s (Oidc.flow_lifetime + 1)))
        in
        let+ r =
          finish ~now:later t key [ ("state", state); ("code", "c0de") ]
        in
        check_error "expired" `No_flow r);
    test "the same state works once" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        let* r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_login "first" r;
        let+ r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_error "second" `No_flow r);
    test "an ID token with another flow's nonce is refused" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        let first = ref "" in
        idp.token_reply <-
          (fun ~nonce ->
            first := rs256 (claims ~nonce ());
            id_token_reply !first);
        let* r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_login "first" r;
        (* The provider (or someone in between) gives the first token again. *)
        let* key, _, state = begin_flow idp t () in
        idp.token_reply <- (fun ~nonce:_ -> id_token_reply !first);
        let* r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_error "replayed" (`Token `Nonce) r;
        let* key, _, state = begin_flow idp t () in
        idp.token_reply <-
          (fun ~nonce:_ -> id_token_reply (rs256 (claims ~nonce:"guess" ())));
        let+ r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_error "other nonce" (`Token `Nonce) r);
    test "a forged ID token from the token endpoint is refused" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        idp.token_reply <-
          (fun ~nonce ->
            id_token_reply (rs256 ~key:(Lazy.force rsa_key2) (claims ~nonce ())));
        let+ r = finish t key [ ("state", state); ("code", "c0de") ] in
        check_error "forged" (`Token `Signature) r);
    test "the provider's error is reported" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        let+ r =
          finish t key
            [
              ("state", state);
              ("error", "access_denied");
              ("error_description", "no");
            ]
        in
        check_error "access_denied" (`Provider "access_denied") r;
        Alcotest.(check (list (pair string string)))
          "no exchange" [] idp.last_params);
    test "a 4xx from the token endpoint is the provider's refusal" (fun () ->
        let refused status reply =
          let idp, t = client () in
          let* key, _, state = begin_flow idp t () in
          idp.token_reply <- (fun ~nonce:_ -> (status, reply));
          finish t key [ ("state", state); ("code", "c0de") ]
        in
        let* r =
          refused 400 (json (`Assoc [ ("error", `String "invalid_client") ]))
        in
        (match r with
        | Error (`Provider m) ->
            Alcotest.(check string)
              "400" "token endpoint: HTTP 400, invalid_client" m
        | _ -> Alcotest.fail "400 is not the provider's refusal");
        let+ r = refused 500 "" in
        match r with
        | Error (`Unavailable _) -> ()
        | _ -> Alcotest.fail "500 is not unavailable");
    test "a failed exchange names the error, not the code" (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        idp.token_reply <-
          (fun ~nonce:_ ->
            (400, json (`Assoc [ ("error", `String "invalid_grant") ])));
        let+ r = finish t key [ ("state", state); ("code", "c0de-secret") ] in
        match r with
        | Ok _ -> Alcotest.fail "accepted"
        | Error e ->
            let m = Oidc.error_message e in
            Alcotest.(check bool)
              "error code" true
              (String.ends_with ~suffix:"invalid_grant" m);
            Alcotest.(check bool)
              "no code" false
              (let rec has i =
                 i + 11 <= String.length m
                 && (String.sub m i 11 = "c0de-secret" || has (i + 1))
               in
               has 0));
    test "keys are fetched again for an unknown key, at most every 5 minutes"
      (fun () ->
        let idp, t = client () in
        let* key, _, state = begin_flow idp t () in
        let* r = finish t key [ ("state", state); ("code", "c") ] in
        check_login "first" r;
        Alcotest.(check int) "fetched once" 1 idp.jwks_fetches;
        (* The provider rotates to a new key. *)
        let rotated = Lazy.force rsa_key2 in
        idp.token_reply <-
          (fun ~nonce ->
            id_token_reply (rs256 ~kid:"rsa2" ~key:rotated (claims ~nonce ())));
        let* key, _, state = begin_flow idp t () in
        let* r = finish t key [ ("state", state); ("code", "c") ] in
        check_error "too soon" (`Token `Unknown_key) r;
        Alcotest.(check int) "not fetched" 1 idp.jwks_fetches;
        idp.jwks <- jwks [ rsa_jwk ~kid:"rsa2" rotated ];
        let later =
          Option.get
            (Ptime.add_span now
               (Ptime.Span.of_int_s Oidc.jwks_refresh_interval))
        in
        let* key, _, state = begin_flow ~now:later idp t () in
        let* r = finish ~now:later t key [ ("state", state); ("code", "c") ] in
        (* The token's iat is [now]; still within 10 minutes. *)
        check_login "after the interval" r;
        Alcotest.(check int) "fetched again" 2 idp.jwks_fetches;
        let* key, _, state = begin_flow ~now:later idp t () in
        idp.token_reply <-
          (fun ~nonce -> id_token_reply (rs256 ~kid:"nope" (claims ~nonce ())));
        let+ r = finish ~now:later t key [ ("state", state); ("code", "c") ] in
        check_error "unknown again" (`Token `Unknown_key) r;
        Alcotest.(check int) "not fetched for it" 2 idp.jwks_fetches);
    test "a full table drops the oldest flow" (fun () ->
        let idp, t = client ~max_flows:3 () in
        let* first = begin_flow idp t 1 in
        let* _ = begin_flow idp t 2 in
        let* _ = begin_flow idp t 3 in
        let* fourth = begin_flow idp t 4 in
        let* r = finish_flow idp t first in
        check_error "the oldest" `No_flow r;
        let+ r = finish_flow idp t fourth in
        Alcotest.(check int) "the newest" 4 (check_login "the newest" r));
    test "a finished flow does not count against the table" (fun () ->
        let idp, t = client ~max_flows:3 () in
        let* a = begin_flow idp t 1 in
        let* b = begin_flow idp t 2 in
        let* c = begin_flow idp t 3 in
        let* r = finish_flow idp t c in
        Alcotest.(check int) "finished" 3 (check_login "finished" r);
        let* d = begin_flow idp t 4 in
        let* e = begin_flow idp t 5 in
        let* r = finish_flow idp t a in
        check_error "the oldest" `No_flow r;
        Lwt_list.iter_s
          (fun (n, f) ->
            let+ r = finish_flow idp t f in
            Alcotest.(check int) "alive" n (check_login "alive" r))
          [ (2, b); (4, d); (5, e) ]);
    test "an unreachable provider does not start a flow" (fun () ->
        let idp, t = client () in
        idp.discovery <- None;
        let* r = Oidc.start t ~now () in
        (match r with
        | Error (`Unavailable _) -> ()
        | _ -> Alcotest.fail "started");
        idp.discovery <- Some (discovery ());
        let* r = Oidc.start t ~now () in
        Alcotest.(check bool) "not tried again at once" false (Result.is_ok r);
        let later = Option.get (Ptime.add_span now (Ptime.Span.of_int_s 11)) in
        let+ r = Oidc.start t ~now:later () in
        Alcotest.(check bool) "tried later" true (Result.is_ok r));
  ]

(* Line breaks, an escape sequence and a C1 control character, with Japanese
   text, which stays as it is. *)
let odd_text = "x\ny\r\027[31m\194\155鍵の会社"
let not_json = "{\"a\": " ^ odd_text ^ "}"

let one_line_tests =
  let error_of = function
    | Ok _ -> Alcotest.fail "no error"
    | Error e -> Tls_peers.check_one_line (Oidc.error_message e)
  in
  let callback ?(query = [ ("code", "c0de") ]) set () =
    let idp, t = client () in
    let* key, _, state = begin_flow idp t () in
    set idp;
    Lwt.map error_of (finish t key (("state", state) :: query))
  in
  [
    test "the error that the browser brings back"
      (callback ~query:[ ("error", odd_text) ] ignore);
    test "the token endpoint's error"
      (callback (fun idp ->
           idp.token_reply <-
             (fun ~nonce:_ ->
               (400, json (`Assoc [ ("error", `String odd_text) ])))));
    test "an ID token that is not JSON"
      (callback (fun idp ->
           idp.token_reply <-
             (fun ~nonce:_ ->
               id_token_reply (Crypto.base64url not_json ^ ".e30.AA"))));
    test "a key set that is not JSON"
      (callback (fun idp -> idp.jwks <- not_json));
    test "a discovery document that is not JSON" (fun () ->
        let _, t = client ~discovery:not_json () in
        Lwt.map error_of (Oidc.discover t ~now));
    test "the database's error, before and after the provider" (fun () ->
        let _, t = client () in
        let fail _ = Lwt.return (Error odd_text) in
        let t = Oidc.with_flows t { put = (fun _ -> fail); take = fail } in
        let* r = Oidc.start t ~now () in
        error_of r;
        Lwt.map error_of (finish t "key" []));
  ]

(* The client's own HTTP, against the fake provider on a loopback port. *)

module Oidc_http = Keystile_oidc.Oidc_http
module Ca = Keystile_ca.Ca

let over_http ~authenticator idp =
  Oidc.create
    {
      issuer = Fake_idp.issuer idp;
      client_id;
      client_secret = None;
      redirect_uri;
    }
    (Oidc_http.http ~authenticator ())

let none_trusted = X509.Authenticator.chain_of_trust ~time:(fun () -> None) []

let round_trip t idp =
  let* r = Oidc.start t ~now:(Ptime_clock.now ()) () in
  match r with
  | Error (`Unavailable e) -> Lwt.return (Error (`Unavailable e))
  | Ok (key, uri) ->
      Oidc.finish t ~now:(Ptime_clock.now ()) ~flow:(Some key)
        (Fake_idp.authorize idp ~subject:"alice" uri)

let http_tests =
  [
    test "a login over HTTP to loopback" (fun () ->
        let* idp = Fake_idp.start () in
        let t = over_http ~authenticator:none_trusted idp in
        let+ r = round_trip t idp in
        match r with
        | Ok ((id : Oidc.identity), ()) ->
            Alcotest.(check string) "subject" "alice" id.subject;
            Alcotest.(check string) "issuer" (Fake_idp.issuer idp) id.issuer
        | Error e -> Alcotest.fail (Oidc.error_message e));
    test "a login over TLS with the provider's CA" (fun () ->
        let now = Ptime_clock.now () in
        let ca = Result.get_ok (Ca.create ~now) in
        let cert, key = Result.get_ok (Ca.leaf ca ~now "localhost") in
        let tls =
          Result.get_ok
            (Tls.Config.server ~certificates:(`Single ([ cert ], key)) ())
        in
        let* idp = Fake_idp.start ~tls () in
        let pem = Filename.temp_file "keystile-idp-ca" ".pem" in
        Out_channel.with_open_bin pem (fun oc ->
            output_string oc (X509.Certificate.encode_pem (Ca.certificate ca)));
        let authenticator = Result.get_ok (Oidc_http.ca_authenticator pem) in
        Sys.remove pem;
        let* r = round_trip (over_http ~authenticator idp) idp in
        (match r with
        | Ok (id, ()) -> Alcotest.(check string) "subject" "alice" id.subject
        | Error e -> Alcotest.fail (Oidc.error_message e));
        let+ r = round_trip (over_http ~authenticator:none_trusted idp) idp in
        match r with
        | Error (`Unavailable _) -> ()
        | _ -> Alcotest.fail "an untrusted certificate was accepted");
    test "a certificate cannot forge lines of the log" (fun () ->
        let p =
          Tls_peers.(serve (chain ~subject:forged_subject "other.test"))
        in
        let* idp = Fake_idp.start ~tls:p.tls () in
        let authenticator =
          X509.Authenticator.chain_of_trust
            ~time:(fun () -> Some (Ptime_clock.now ()))
            [ p.trusted ]
        in
        let+ r = round_trip (over_http ~authenticator idp) idp in
        match r with
        | Ok _ -> Alcotest.fail "connected"
        | Error e -> Tls_peers.check_one_line (Oidc.error_message e));
    test "plain HTTP to another host is refused before connecting" (fun () ->
        let http = Oidc_http.http ~authenticator:none_trusted () in
        Lwt.catch
          (fun () ->
            let+ _ = http.get (Uri.of_string "http://192.0.2.1/x") in
            Alcotest.fail "sent")
          (function
            | Failure m ->
                Alcotest.(check string)
                  "refused" "http://192.0.2.1/x is not HTTPS" m;
                Lwt.return_unit
            | e -> Lwt.fail e));
    test "TLS to a name that is not a host name is refused before connecting"
      (fun () ->
        let http = Oidc_http.http ~authenticator:none_trusted () in
        Lwt.catch
          (fun () ->
            let+ _ = http.get (Uri.of_string "https://a_b.invalid/") in
            Alcotest.fail "sent")
          (function
            | Failure m ->
                Alcotest.(check string)
                  "refused" "a_b.invalid is not a host name" m;
                Lwt.return_unit
            | e -> Lwt.fail e));
    sync "a CA file must hold a certificate" (fun () ->
        let empty = Filename.temp_file "keystile-idp-ca" ".pem" in
        Alcotest.(check bool)
          "empty" true
          (Result.is_error (Oidc_http.ca_authenticator empty));
        Sys.remove empty;
        Alcotest.(check bool)
          "missing" true
          (Result.is_error (Oidc_http.ca_authenticator "/nonexistent/ca.pem")));
  ]

let () =
  Lwt_main.run
    (Alcotest_lwt.run "oidc"
       [
         ("discovery and keys", discovery_tests);
         ("ID tokens", token_tests);
         ("flow", flow_tests);
         ("one line of the log", one_line_tests);
         ("HTTP", http_tests);
       ])
