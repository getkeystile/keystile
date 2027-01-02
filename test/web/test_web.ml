open Lwt.Syntax
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto
module Ca = Keystile_ca.Ca
module Api = Keystile_web.Api
module Master_key = Keystile_web.Master_key

let fast = { Crypto.log_n = 10; r = 8; p = 1 }
let master = "master password 1"
let owner_password = "owner password 1"

type env = {
  api : Api.t;
  token : string;
  store : Store.t;
  endpoint : Fake_token_endpoint.t;
}

(* The CA of the fake token endpoint, which the API trusts. *)
let endpoint_ca = lazy (Result.get_ok (Ca.create ~now:(Ptime_clock.now ())))

let start_endpoint () =
  let ca = Lazy.force endpoint_ca in
  let cert, key =
    Result.get_ok (Ca.leaf ca ~now:(Ptime_clock.now ()) "localhost")
  in
  let tls =
    Result.get_ok (Tls.Config.server ~certificates:(`Single ([ cert ], key)) ())
  in
  Fake_token_endpoint.start ~tls ~refresh_token:"refresh-0" ()

let endpoint_http () =
  Keystile_oauth.Oauth.http
    ~authenticator:
      (X509.Authenticator.chain_of_trust
         ~time:(fun () -> Some (Ptime_clock.now ()))
         [ Ca.certificate (Lazy.force endpoint_ca) ])
    ~allow_address:(fun _ -> true)
    ()

let with_env f =
  Crypto.init_rng ();
  Test_db.with_store @@ fun store ->
  let raw_dek = Crypto.random 32 in
  let dek = Result.get_ok (Crypto.key_of_string raw_dek) in
  let* r =
    Master_key.create store
      (Crypto.wrap_dek ~params:fast ~password:master raw_dek)
  in
  Alcotest.(check bool) "the master key" true (Result.get_ok r);
  let* _ = Ca.load_or_create store dek in
  let* u =
    Store.create_user store ~email:"owner@example.com"
      ~password_hash:(Crypto.hash_password ~params:fast owner_password)
      ~instance_role:Owner
  in
  let u = Result.get_ok u in
  let token = Crypto.new_token Crypto.Api in
  let* _ =
    Store.create_api_token store ~user_id:u.id ~name:"test"
      ~token_hash:(Crypto.hash_token token) ~expires_at:None
  in
  let api : Api.t =
    {
      store;
      dek;
      proxy = Some ("127.0.0.1", 14322);
      scrypt = fast;
      now = Ptime_clock.now;
      limiter = Keystile_web.Limiter.create ();
      secure_cookies = false;
      oidc = None;
      password_login = true;
      max_sessions_per_agent = Store.max_active_sessions;
      oauth = endpoint_http ();
      connect_callback =
        Some (Uri.of_string "https://keystile.example/oauth/callback");
      api_url = Some "https://keystile.example";
    }
  in
  let* endpoint = start_endpoint () in
  f { api; token; store; endpoint }

type auth = Token of string | Basic of string * string | Anonymous

let call env ?(auth = Token env.token) ?client ?raw meth target ?body () =
  let headers =
    match auth with
    | Token t -> [ ("Authorization", "Bearer " ^ t) ]
    | Basic (u, p) ->
        [ ("Authorization", "Basic " ^ Base64.encode_string (u ^ ":" ^ p)) ]
    | Anonymous -> []
  in
  let body =
    match (raw, body) with
    | Some raw, _ -> raw
    | None, Some j -> Yojson.Safe.to_string j
    | None, None -> ""
  in
  let req = Dream.request ~method_:meth ~target ~headers body in
  Option.iter (Dream.set_client req) client;
  let* resp = Api.handler env.api req in
  let+ text = Dream.body resp in
  (Dream.status_to_int (Dream.status resp), text)

let call_json env ?auth ?client meth target ?body () =
  let+ status, text = call env ?auth ?client meth target ?body () in
  (status, if text = "" then `Null else Yojson.Safe.from_string text)

let member = Yojson.Safe.Util.member
let to_string = Yojson.Safe.Util.to_string
let items j = Yojson.Safe.Util.(member "items" j |> to_list)

let expect what status (got, j) =
  if got <> status then
    Alcotest.failf "%s: expected %d, got %d %s" what status got
      (Yojson.Safe.to_string j);
  j

let test name f = Alcotest_lwt.test_case name `Quick (fun _ () -> with_env f)

let owner_id env =
  let+ u =
    Store.find_user_by_email env.store "owner@example.com"
    |> Lwt.map (function
      | Ok (Some (u : Store.user)) -> u
      | _ -> Alcotest.fail "no owner")
  in
  u.id

let bearer_service =
  `Assoc
    [
      ("name", `String "github");
      ("host", `String "api.github.com");
      ( "auth",
        `Assoc [ ("type", `String "bearer"); ("token", `String "GITHUB_TOKEN") ]
      );
    ]

let tests =
  [
    test "health and the CA need no token" (fun env ->
        let* j = call_json env ~auth:Anonymous `GET "/healthz" () in
        let j = expect "healthz" 200 j in
        Alcotest.(check string) "status" "ok" (to_string (member "status" j));
        let+ status, pem = call env ~auth:Anonymous `GET "/api/v1/ca.pem" () in
        Alcotest.(check int) "ca" 200 status;
        Alcotest.(check bool)
          "pem" true
          (String.starts_with ~prefix:"-----BEGIN CERTIFICATE-----" pem));
    test "a token is required" (fun env ->
        let* r = call_json env ~auth:Anonymous `GET "/api/v1/vaults" () in
        let j = expect "no token" 401 r in
        Alcotest.(check string)
          "code" "unauthorized"
          (to_string (member "error" j));
        let* r =
          call_json env ~auth:(Token "ks_api_nope") `GET "/api/v1/vaults" ()
        in
        let _ = expect "bad token" 401 r in
        let+ r = call_json env `GET "/api/v1/nowhere" () in
        let j = expect "no route" 404 r in
        Alcotest.(check string)
          "code" "not_found"
          (to_string (member "error" j)));
    test "a body that is not JSON is refused without quoting it" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "create vault" 201 r in
        (* Yojson's message quotes the body from where it breaks. *)
        let cases =
          [
            ( {|{"value": "sk-abcdefghijklmnop"x0123456789"}|},
              "x0123456789",
              "the body is not valid JSON (line 1, bytes 31-44)" );
            ( {|{"value": "ab\qsecretrest"}|},
              "qsecretrest",
              "the body is not valid JSON (line 1, bytes 14-27)" );
            ( {|{"value": "abcsecret|},
              "abcsecret",
              "the body is not valid JSON (line 1, bytes 19-20)" );
            ("", "", "the body is not valid JSON");
          ]
        in
        Lwt_list.iter_s
          (fun (raw, secret, message) ->
            let+ status, text =
              call env `PUT "/api/v1/vaults/main/credentials/T" ~raw ()
            in
            Alcotest.(check int) "status" 400 status;
            Alcotest.(check string)
              "message" message
              (to_string (member "message" (Yojson.Safe.from_string text)));
            let n = String.length secret in
            let rec go i =
              i + n <= String.length text
              && (String.sub text i n = secret || go (i + 1))
            in
            if n > 0 && go 0 then
              Alcotest.failf "the value is in the answer: %s" text)
          cases);
    test "vaults, credentials, services, agents and sessions" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let v = expect "create vault" 201 r in
        Alcotest.(check string)
          "default policy" "deny"
          (to_string (member "unmatched_host_policy" v));
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "duplicate" 409 r in
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "No") ])
            ()
        in
        let _ = expect "bad name" 422 r in
        let* r =
          call_json env `PATCH "/api/v1/vaults/main"
            ~body:(`Assoc [ ("unmatched_host_policy", `String "passthrough") ])
            ()
        in
        let v = expect "patch" 200 r in
        Alcotest.(check string)
          "policy" "passthrough"
          (to_string (member "unmatched_host_policy" v));
        (* A service needs its credential first. *)
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:bearer_service ()
        in
        let _ = expect "missing credential" 422 r in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/GITHUB_TOKEN"
            ~body:(`Assoc [ ("value", `String "ghp_secret") ])
            ()
        in
        let _ = expect "set credential" 204 r in
        let* status, text =
          call env `GET "/api/v1/vaults/main/credentials" ()
        in
        Alcotest.(check int) "list credentials" 200 status;
        Alcotest.(check bool)
          "value never shown" false
          (let n = String.length "ghp_secret" in
           let rec go i =
             i + n <= String.length text
             && (String.sub text i n = "ghp_secret" || go (i + 1))
           in
           go 0);
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:bearer_service ()
        in
        let s = expect "create service" 201 r in
        Alcotest.(check string)
          "host" "api.github.com"
          (to_string (member "host" s));
        let* r =
          call_json env `DELETE "/api/v1/vaults/main/credentials/GITHUB_TOKEN"
            ()
        in
        let _ = expect "credential in use" 409 r in
        let* r =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let _ = expect "create agent" 201 r in
        let session =
          `Assoc [ ("agent", `String "bot"); ("vault", `String "main") ]
        in
        let* r = call_json env `POST "/api/v1/sessions" ~body:session () in
        let _ = expect "no access yet" 422 r in
        let* r = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let _ = expect "grant" 204 r in
        let* r =
          call_json env `POST "/api/v1/sessions"
            ~body:
              (`Assoc
                 [
                   ("agent", `String "bot");
                   ("vault", `String "main");
                   ("ttl_seconds", `Int 10);
                 ])
            ()
        in
        let _ = expect "ttl too short" 422 r in
        let* r = call_json env `POST "/api/v1/sessions" ~body:session () in
        let s = expect "create session" 201 r in
        let token = to_string (member "token" s) in
        Alcotest.(check string)
          "proxy url"
          (Printf.sprintf "http://%s:main@127.0.0.1:14322" token)
          (to_string (member "proxy_url" s));
        (* The agent's view of its session. *)
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/session" () in
        let j = expect "session" 200 r in
        Alcotest.(check string) "vault" "main" (to_string (member "vault" j));
        Alcotest.(check (list string))
          "keys" [ "GITHUB_TOKEN" ]
          (List.map
             (fun s ->
               member "credential_keys" s |> Yojson.Safe.Util.to_list
               |> List.map to_string)
             (Yojson.Safe.Util.to_list (member "services" j))
          |> List.concat);
        (* An agent's token does not open the management API. *)
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/vaults" () in
        let _ = expect "agent on the API" 401 r in
        let* r = call_json env `GET "/api/v1/sessions?agent=bot" () in
        let l = expect "list sessions" 200 r in
        Alcotest.(check int) "one session" 1 (List.length (items l));
        let id = to_string (member "id" s) in
        let* r = call_json env `DELETE ("/api/v1/sessions/" ^ id) () in
        let _ = expect "revoke" 204 r in
        let+ r = call_json env ~auth:(Token token) `GET "/api/v1/session" () in
        let _ = expect "revoked session" 401 r in
        ());
    test "a session's label" (fun env ->
        let post path body =
          let* r = call_json env `POST path ~body () in
          Lwt.return (expect path 201 r)
        in
        let* v = post "/api/v1/vaults" (`Assoc [ ("name", `String "main") ]) in
        let* _ = post "/api/v1/agents" (`Assoc [ ("name", `String "bot") ]) in
        let* r = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let _ = expect "grant" 204 r in
        let session label =
          `Assoc
            [
              ("agent", `String "bot");
              ("vault", `String "main");
              ("label", `String label);
            ]
        in
        let* r =
          call_json env `POST "/api/v1/sessions" ~body:(session "job 1") ()
        in
        let _ = expect "a space" 422 r in
        let* r =
          call_json env `POST "/api/v1/sessions"
            ~body:(session (String.make 65 'a'))
            ()
        in
        let _ = expect "too long" 422 r in
        let* s = post "/api/v1/sessions" (session "ci:run/42") in
        Alcotest.(check string)
          "created" "ci:run/42"
          (to_string (member "label" s));
        let token = to_string (member "token" s) in
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/session" () in
        let j = expect "the agent's view" 200 r in
        Alcotest.(check string)
          "agent" "ci:run/42"
          (to_string (member "label" j));
        let* r = call_json env `GET "/api/v1/sessions" () in
        let l = expect "list" 200 r in
        Alcotest.(check (list string))
          "listed" [ "ci:run/42" ]
          (List.map (fun s -> to_string (member "label" s)) (items l));
        (* The request log keeps it, and filters by it. *)
        let entry session_label : Store.log_entry =
          {
            log_id = 0;
            time = Ptime_clock.now ();
            vault_id = to_string (member "id" v);
            agent_name = "bot";
            session_id = None;
            session_label;
            meth = "GET";
            scheme = "https";
            host = "api.example.com";
            port = 443;
            path = "/";
            service_name = None;
            decision = "denied";
            credential_keys = [];
            status = 403;
            upstream_status = None;
            error = None;
            duration_ms = 1;
            request_bytes = 0;
            response_bytes = 0;
            agent_token_id = None;
            agent_token_name = None;
          }
        in
        let* r = Store.insert_log env.store (entry (Some "ci:run/42")) in
        Result.get_ok r;
        let* r = Store.insert_log env.store (entry None) in
        Result.get_ok r;
        let+ r =
          call_json env `GET "/api/v1/vaults/main/logs?label=ci%3Arun%2F42" ()
        in
        let l = expect "logs" 200 r in
        Alcotest.(check (list string))
          "logs" [ "ci:run/42" ]
          (List.map (fun e -> to_string (member "session_label" e)) (items l)));
    test "the server sets how many sessions an agent may have" (fun env ->
        let env =
          { env with api = { env.api with max_sessions_per_agent = 1 } }
        in
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "create vault" 201 r in
        let* r =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let _ = expect "create agent" 201 r in
        let* r = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let _ = expect "grant" 204 r in
        let session =
          `Assoc [ ("agent", `String "bot"); ("vault", `String "main") ]
        in
        let* r = call_json env `POST "/api/v1/sessions" ~body:session () in
        let _ = expect "first" 201 r in
        let+ r = call_json env `POST "/api/v1/sessions" ~body:session () in
        let j = expect "second" 409 r in
        Alcotest.(check string)
          "names the flag"
          "the agent has 1 active sessions and --max-sessions-per-agent allows \
           1; revoke one or wait for one to expire"
          (to_string (member "message" j)));
    test "a run token only creates and revokes its agent's sessions" (fun env ->
        let post path body =
          let* r = call_json env `POST path ~body () in
          Lwt.return (expect path 201 r)
        in
        let* _ = post "/api/v1/vaults" (`Assoc [ ("name", `String "main") ]) in
        let* _ = post "/api/v1/vaults" (`Assoc [ ("name", `String "other") ]) in
        let* _ = post "/api/v1/agents" (`Assoc [ ("name", `String "bot") ]) in
        let* _ = post "/api/v1/agents" (`Assoc [ ("name", `String "spy") ]) in
        let grant path =
          let+ r = call_json env `PUT path () in
          ignore (expect path 204 r)
        in
        let* () = grant "/api/v1/agents/bot/vaults/main" in
        let* () = grant "/api/v1/agents/bot/vaults/other" in
        let* () = grant "/api/v1/agents/spy/vaults/main" in
        let run_body agent vault =
          `Assoc
            [
              ("name", `String "laptop");
              ("agent", `String agent);
              ("vault", `String vault);
            ]
        in
        let* r =
          call_json env `POST "/api/v1/run-tokens"
            ~body:(run_body "spy" "other") ()
        in
        let _ = expect "no access" 422 r in
        let* r = post "/api/v1/run-tokens" (run_body "bot" "main") in
        let run = to_string (member "token" r) in
        let run_id = to_string (member "id" r) in
        Alcotest.(check bool)
          "prefix" true
          (String.starts_with ~prefix:"ks_run_" run);
        Alcotest.(check string) "agent" "bot" (to_string (member "agent" r));
        let* r = call_json env `GET "/api/v1/run-tokens?agent=bot" () in
        let l = expect "list" 200 r in
        Alcotest.(check (list string))
          "listed" [ run_id ]
          (List.map (fun j -> to_string (member "id" j)) (items l));
        Alcotest.(check bool)
          "no secret in the list" false
          (List.exists (fun j -> member "token" j <> `Null) (items l));
        (* Every other route of the API is closed to it. *)
        let sample path =
          String.split_on_char '/' path
          |> List.map (fun seg ->
              if String.length seg > 0 && seg.[0] = '{' then "x" else seg)
          |> String.concat "/"
        in
        let open_to_run =
          [
            ("GET", "/healthz");
            ("GET", "/api/v1/ca.pem");
            ("GET", "/api/v1/session");
            ("POST", "/api/v1/sessions");
            ("DELETE", "/api/v1/sessions/{id}");
          ]
        in
        let* () =
          Lwt_list.iter_s
            (fun (m, path) ->
              if List.mem (m, path) open_to_run then Lwt.return_unit
              else
                let+ status, text =
                  call env ~auth:(Token run) (Dream.string_to_method m)
                    (sample path) ~body:(`Assoc []) ()
                in
                if status <> 403 then
                  Alcotest.failf "%s %s with a run token: %d %s" m path status
                    text)
            Api.routes
        in
        (* It makes sessions of its agent on its vault only. *)
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:(`Assoc []) ()
        in
        let mine = expect "own session" 201 r in
        Alcotest.(check string)
          "its agent" "bot"
          (to_string (member "agent" mine));
        Alcotest.(check string)
          "its vault" "main"
          (to_string (member "vault" mine));
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:
              (`Assoc [ ("agent", `String "bot"); ("vault", `String "main") ])
            ()
        in
        let _ = expect "named" 201 r in
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:(`Assoc [ ("agent", `String "spy") ])
            ()
        in
        let _ = expect "another agent" 403 r in
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:(`Assoc [ ("vault", `String "other") ])
            ()
        in
        let _ = expect "another vault" 403 r in
        (* It revokes only the sessions it made. *)
        let* r =
          call_json env `POST "/api/v1/sessions"
            ~body:
              (`Assoc [ ("agent", `String "bot"); ("vault", `String "main") ])
            ()
        in
        let owners = expect "owner's session" 201 r in
        let* r =
          call_json env ~auth:(Token run) `DELETE
            ("/api/v1/sessions/" ^ to_string (member "id" owners))
            ()
        in
        let _ = expect "owner's session" 404 r in
        let* r =
          call_json env ~auth:(Token run) `DELETE
            ("/api/v1/sessions/" ^ to_string (member "id" mine))
            ()
        in
        let _ = expect "own session" 204 r in
        (* Revoking the run token revokes its sessions too. *)
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:(`Assoc []) ()
        in
        let last = expect "another session" 201 r in
        let* r = call_json env `DELETE ("/api/v1/run-tokens/" ^ run_id) () in
        let _ = expect "revoke run token" 204 r in
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:(`Assoc []) ()
        in
        let _ = expect "revoked run token" 401 r in
        let* r =
          call_json env
            ~auth:(Token (to_string (member "token" last)))
            `GET "/api/v1/session" ()
        in
        let _ = expect "its session" 401 r in
        let+ r =
          call_json env
            ~auth:(Token (to_string (member "token" owners)))
            `GET "/api/v1/session" ()
        in
        ignore (expect "the owner's session" 200 r));
    test "removing access revokes the run tokens and sessions of the pair"
      (fun env ->
        let post ?auth path body =
          let* r = call_json env ?auth `POST path ~body () in
          Lwt.return (expect path 201 r)
        in
        let* _ = post "/api/v1/vaults" (`Assoc [ ("name", `String "main") ]) in
        let* _ = post "/api/v1/vaults" (`Assoc [ ("name", `String "other") ]) in
        let* _ = post "/api/v1/agents" (`Assoc [ ("name", `String "bot") ]) in
        let put_or_delete meth path status =
          let+ r = call_json env meth path () in
          ignore (expect path status r)
        in
        let* () = put_or_delete `PUT "/api/v1/agents/bot/vaults/main" 204 in
        let* () = put_or_delete `PUT "/api/v1/agents/bot/vaults/other" 204 in
        let run_token vault =
          let+ r =
            post "/api/v1/run-tokens"
              (`Assoc
                 [
                   ("name", `String "laptop");
                   ("agent", `String "bot");
                   ("vault", `String vault);
                 ])
          in
          to_string (member "token" r)
        in
        let* run_main = run_token "main" in
        let* run_other = run_token "other" in
        let session ?auth vault =
          let+ r =
            post ?auth "/api/v1/sessions"
              (`Assoc [ ("agent", `String "bot"); ("vault", `String vault) ])
          in
          to_string (member "token" r)
        in
        let* by_run = session ~auth:(Token run_main) "main" in
        let* by_owner = session "main" in
        let* on_other = session ~auth:(Token run_other) "other" in
        let* () = put_or_delete `DELETE "/api/v1/agents/bot/vaults/main" 204 in
        let* () = put_or_delete `PUT "/api/v1/agents/bot/vaults/main" 204 in
        let check_session what token status =
          let+ r =
            call_json env ~auth:(Token token) `GET "/api/v1/session" ()
          in
          ignore (expect what status r)
        in
        let* () = check_session "the run token's session" by_run 401 in
        let* () = check_session "the owner's session" by_owner 401 in
        let* () = check_session "a session on another vault" on_other 200 in
        let* r =
          call_json env ~auth:(Token run_main) `POST "/api/v1/sessions"
            ~body:(`Assoc []) ()
        in
        let _ = expect "the old run token" 401 r in
        let* r = call_json env `GET "/api/v1/run-tokens?agent=bot" () in
        let l = expect "list" 200 r in
        Alcotest.(check (list string))
          "left" [ "other" ]
          (List.map (fun j -> to_string (member "vault" j)) (items l));
        let+ r =
          call_json env ~auth:(Token run_other) `POST "/api/v1/sessions"
            ~body:(`Assoc []) ()
        in
        ignore (expect "the run token of another vault" 201 r));
    test "paging" (fun env ->
        let* () =
          Lwt_list.iter_s
            (fun n ->
              let+ r =
                call_json env `POST "/api/v1/agents"
                  ~body:(`Assoc [ ("name", `String n) ])
                  ()
              in
              ignore (expect "agent" 201 r))
            [ "agent-c"; "agent-a"; "agent-b" ]
        in
        let* r = call_json env `GET "/api/v1/agents?limit=2" () in
        let j = expect "page 1" 200 r in
        Alcotest.(check (list string))
          "first" [ "agent-a"; "agent-b" ]
          (List.map (fun a -> to_string (member "name" a)) (items j));
        let cursor = to_string (member "next_cursor" j) in
        let+ r =
          call_json env `GET ("/api/v1/agents?limit=2&cursor=" ^ cursor) ()
        in
        let j = expect "page 2" 200 r in
        Alcotest.(check (list string))
          "second" [ "agent-c" ]
          (List.map (fun a -> to_string (member "name" a)) (items j));
        Alcotest.(check bool) "last" true (member "next_cursor" j = `Null));
    test "tokens with the owner's password, and its limit" (fun env ->
        let body = `Assoc [ ("name", `String "cli") ] in
        let* r =
          call_json env
            ~auth:(Basic ("owner@example.com", owner_password))
            `POST "/api/v1/tokens" ~body ()
        in
        let j = expect "basic" 201 r in
        let token = to_string (member "token" j) in
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/tokens" () in
        let l = expect "list" 200 r in
        Alcotest.(check int) "two tokens" 2 (List.length (items l));
        let* () =
          Lwt_list.iter_s
            (fun _ ->
              let+ r =
                call_json env
                  ~auth:(Basic ("owner@example.com", "wrong password!"))
                  `POST "/api/v1/tokens" ~body ()
              in
              ignore (expect "wrong" 401 r))
            [ 1; 2; 3; 4; 5 ]
        in
        let+ r =
          call_json env
            ~auth:(Basic ("owner@example.com", owner_password))
            `POST "/api/v1/tokens" ~body ()
        in
        let _ = expect "limited" 429 r in
        ());
    test "failed passwords from one address are limited across connections"
      (fun env ->
        let body = `Assoc [ ("name", `String "cli") ] in
        let attempt ?(password = "wrong password!") ~client email =
          call_json env ~client
            ~auth:(Basic (email, password))
            `POST "/api/v1/tokens" ~body ()
        in
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let+ r =
                attempt
                  ~client:(Printf.sprintf "[2001:db8::1]:%d" (40000 + i))
                  "other@example.com"
              in
              ignore (expect "wrong" 401 r))
            [ 1; 2; 3; 4; 5 ]
        in
        let* r = attempt ~client:"[2001:db8::1]:50000" "other@example.com" in
        let _ = expect "same address and email, new port" 429 r in
        (* Failures with other emails do not lock the owner out. *)
        let* r =
          attempt ~client:"[2001:db8::1]:50001" ~password:owner_password
            "owner@example.com"
        in
        let _ = expect "same address, the owner" 201 r in
        (* Many emails from one address hit the limit per address. *)
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let+ r =
                attempt ~client:"192.0.2.9:40000"
                  (Printf.sprintf "nobody%d@example.com" i)
              in
              ignore (expect "unknown email" 401 r))
            (List.init 100 Fun.id)
        in
        let+ r =
          attempt ~client:"192.0.2.9:40001" ~password:owner_password
            "owner@example.com"
        in
        let _ = expect "too many from one address" 429 r in
        ());
    test "IPv6 addresses in one /64 share a limit" (fun env ->
        let body = `Assoc [ ("name", `String "cli") ] in
        let attempt ~client password =
          call_json env ~client
            ~auth:(Basic ("owner@example.com", password))
            `POST "/api/v1/tokens" ~body ()
        in
        let* () =
          Lwt_list.iter_s
            (fun client ->
              let+ r = attempt ~client "wrong password!" in
              ignore (expect "wrong" 401 r))
            [
              "[2001:db8::1]:40000";
              "[2001:db8::2]:40000";
              "[2001:db8::3]:40000";
              "[2001:db8::4]:40000";
              (* The last address of the /64. *)
              "[2001:db8::ffff:ffff:ffff:ffff]:40000";
            ]
        in
        let* r = attempt ~client:"[2001:db8::ffff]:40000" owner_password in
        let _ = expect "same /64" 429 r in
        let+ r = attempt ~client:"[2001:db8:0:1::1]:40000" owner_password in
        let _ = expect "another /64" 201 r in
        ());
    test "failed passwords for one email are limited across addresses"
      (fun env ->
        let body = `Assoc [ ("name", `String "cli") ] in
        let attempt i password =
          call_json env
            ~client:(Printf.sprintf "192.0.2.%d:40000" i)
            ~auth:(Basic ("owner@example.com", password))
            `POST "/api/v1/tokens" ~body ()
        in
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let+ r = attempt i "wrong password!" in
              ignore (expect "wrong" 401 r))
            (List.init 20 (fun i -> i + 1))
        in
        let+ r = attempt 100 owner_password in
        let _ = expect "a new address" 429 r in
        ());
    test "attempts sent together are limited" (fun env ->
        let body = `Assoc [ ("name", `String "cli") ] in
        let+ statuses =
          Lwt_list.map_p
            (fun i ->
              let+ status, _ =
                call_json env
                  ~client:(Printf.sprintf "192.0.2.3:%d" (40000 + i))
                  ~auth:(Basic ("owner@example.com", "wrong password!"))
                  `POST "/api/v1/tokens" ~body ()
              in
              status)
            (List.init 30 Fun.id)
        in
        let count n = List.length (List.filter (( = ) n) statuses) in
        Alcotest.(check int) "wrong" 5 (count 401);
        Alcotest.(check int) "refused" 25 (count 429));
    test "large bodies are refused before they are read" (fun env ->
        let send ?(headers = []) target body =
          let req = Dream.request ~method_:`POST ~target ~headers body in
          let* resp = Api.handler env.api req in
          let+ text = Dream.body resp in
          (Dream.status_to_int (Dream.status resp), text)
        in
        let auth = [ ("Authorization", "Bearer " ^ env.token) ] in
        (* Content-Length alone decides: the body is not read. *)
        let* status, _ =
          send
            ~headers:(("Content-Length", "2000000000") :: auth)
            "/api/v1/vaults" "{}"
        in
        Alcotest.(check int) "length over the limit" 413 status;
        (* Without a length, the body is counted while it is read. *)
        let* status, text =
          send ~headers:auth "/api/v1/vaults"
            (String.make (Keystile_web.Body_limit.api_limit + 1) ' ')
        in
        Alcotest.(check int) "chunked over the limit" 413 status;
        Alcotest.(check string)
          "code" "body_too_large"
          Yojson.Safe.Util.(
            member "error" (Yojson.Safe.from_string text) |> to_string);
        let+ status, _ =
          send ~headers:auth "/api/v1/vaults"
            ("{\"name\": \"big\"}" ^ String.make 100_000 ' ')
        in
        Alcotest.(check int) "under the limit" 201 status);
    Alcotest_lwt.test_case_sync "client keys leave out the port" `Quick
      (fun () ->
        List.iter
          (fun (client, key) ->
            Alcotest.(check string)
              client key
              (Keystile_web.Limiter.client_key client))
          [
            ("192.0.2.1:1234", "client:192.0.2.1");
            ("[2001:db8::1]:1234", "client:2001:db8::/64");
            ("2001:db8::1:1234", "client:2001:db8::/64");
            ("[2001:db8::ffff:ffff:ffff:ffff]:1", "client:2001:db8::/64");
            ("[2001:db8:0:1::5]:1234", "client:2001:db8:0:1::/64");
            ("[::ffff:192.0.2.1]:1234", "client:::ffff:192.0.2.1");
            ("unix", "client:unix");
          ]);
    test "users and passwords" (fun env ->
        let* r =
          call_json env `POST "/api/v1/users"
            ~body:
              (`Assoc
                 [
                   ("email", `String "two@example.com");
                   ("password", `String "short");
                 ])
            ()
        in
        let _ = expect "short password" 422 r in
        let* r =
          call_json env `POST "/api/v1/users"
            ~body:
              (`Assoc
                 [
                   ("email", `String "two@example.com");
                   ("password", `String "second password");
                 ])
            ()
        in
        let u = expect "create" 201 r in
        let* r =
          call_json env `DELETE
            ("/api/v1/users/" ^ to_string (member "id" u))
            ()
        in
        let _ = expect "delete" 204 r in
        let* r = call_json env `GET "/api/v1/users" () in
        let l = expect "list" 200 r in
        let me = List.hd (items l) in
        let* r =
          call_json env `DELETE
            ("/api/v1/users/" ^ to_string (member "id" me))
            ()
        in
        let _ = expect "last owner" 409 r in
        let* r =
          call_json env `PUT "/api/v1/me/password"
            ~body:
              (`Assoc
                 [
                   ("current", `String "wrong password!");
                   ("new", `String "a new password");
                 ])
            ()
        in
        let _ = expect "wrong current" 403 r in
        let+ r =
          call_json env `PUT "/api/v1/me/password"
            ~body:
              (`Assoc
                 [
                   ("current", `String owner_password);
                   ("new", `String "a new password");
                 ])
            ()
        in
        let _ = expect "change" 204 r in
        ());
    test "master password and settings" (fun env ->
        let* r =
          call_json env `PUT "/api/v1/master-password"
            ~body:
              (`Assoc
                 [
                   ("current", `String "wrong password!");
                   ("new", `String "new master password");
                 ])
            ()
        in
        let _ = expect "wrong" 403 r in
        let* r =
          call_json env `PUT "/api/v1/master-password"
            ~body:
              (`Assoc
                 [
                   ("current", `String master);
                   ("new", `String "new master password");
                 ])
            ()
        in
        let _ = expect "change" 204 r in
        let* r =
          Master_key.unlock env.store ~master_password:"new master password"
        in
        Alcotest.(check bool) "new password opens" true (Result.is_ok r);
        let* r = call_json env `GET "/api/v1/settings" () in
        let j = expect "settings" 200 r in
        Alcotest.(check int)
          "days" 7
          (Yojson.Safe.Util.to_int (member "log_retention_days" j));
        let* r =
          call_json env `PATCH "/api/v1/settings"
            ~body:(`Assoc [ ("log_retention_days", `Int (-1)) ])
            ()
        in
        let _ = expect "negative" 422 r in
        let+ r =
          call_json env `PATCH "/api/v1/settings"
            ~body:(`Assoc [ ("log_retention_days", `Int 3) ])
            ()
        in
        let j = expect "patch" 200 r in
        Alcotest.(check int)
          "days" 3
          (Yojson.Safe.Util.to_int (member "log_retention_days" j)));
    test "a substitution names where it replaces" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/T"
            ~body:(`Assoc [ ("value", `String "a value") ])
            ()
        in
        let _ = expect "credential" 204 r in
        let service ?surfaces ?(extra = []) name =
          `Assoc
            ([
               ("name", `String name);
               ("host", `String (name ^ ".example.com"));
               ("auth", `Assoc [ ("type", `String "none") ]);
               ( "substitutions",
                 `List
                   [
                     `Assoc
                       ([
                          ("key", `String "T"); ("placeholder", `String "__t__");
                        ]
                       @
                       match surfaces with
                       | None -> []
                       | Some l ->
                           [ ("in", `List (List.map (fun x -> `String x) l)) ]);
                   ] );
             ]
            @ extra)
        in
        let refused what body sub =
          let+ r =
            call_json env `POST "/api/v1/vaults/main/services" ~body ()
          in
          let j = expect what 422 r in
          Alcotest.(check string) what sub (to_string (member "message" j))
        in
        let* () =
          refused "in left out" (service "svc-a")
            "the substitution T replaces in headers: name them in \
             substitution_headers"
        in
        let* () =
          refused "header and body"
            (service ~surfaces:[ "header"; "body" ]
               ~extra:
                 [ ("substitution_query_params", `List [ `String "token" ]) ]
               "svc-b")
            "the substitution T replaces in headers: name them in \
             substitution_headers"
        in
        let* () =
          refused "query"
            (service ~surfaces:[ "query" ]
               ~extra:[ ("substitution_headers", `List [ `String "X-Key" ]) ]
               "svc-c")
            "the substitution T replaces in the query: name the parameters in \
             substitution_query_params"
        in
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:(service ~surfaces:[ "body" ] "svc-d")
            ()
        in
        let _ = expect "body needs no names" 201 r in
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:
              (service ~surfaces:[ "header"; "query" ]
                 ~extra:
                   [
                     ("substitution_headers", `List [ `String "X-Key" ]);
                     ("substitution_query_params", `List [ `String "token" ]);
                   ]
                 "svc-e")
            ()
        in
        let _ = expect "both named" 201 r in
        let+ r =
          call_json env `PUT "/api/v1/vaults/main/services/svc-d"
            ~body:(service ~surfaces:[ "header" ] "svc-d")
            ()
        in
        let _ = expect "replacing checks too" 422 r in
        ());
  ]

(* Every body that the API reads refuses keys it does not know, with 422,
   and takes the same body without them. *)
let with_extra = function
  | `Assoc kvs -> `Assoc (kvs @ [ ("extra", `Bool true) ])
  | j -> j

let body_routes =
  let agent_vault =
    [ ("agent", `String "agent-one"); ("vault", `String "vault-one") ]
  in
  [
    ( `POST,
      "/api/v1/users",
      `Assoc
        [
          ("email", `String "two@example.com");
          ("password", `String "another password 1");
        ],
      201 );
    ( `PATCH,
      "/api/v1/users/{owner}",
      `Assoc [ ("instance_role", `String "owner") ],
      200 );
    (`POST, "/api/v1/tokens", `Assoc [ ("name", `String "second") ], 201);
    (`POST, "/api/v1/vaults", `Assoc [ ("name", `String "vault-one") ], 201);
    ( `PATCH,
      "/api/v1/vaults/vault-one",
      `Assoc [ ("unmatched_host_policy", `String "passthrough") ],
      200 );
    ( `PUT,
      "/api/v1/vaults/vault-one/credentials/GITHUB_TOKEN",
      `Assoc [ ("value", `String "secret") ],
      204 );
    (`POST, "/api/v1/agents", `Assoc [ ("name", `String "agent-one") ], 201);
    ( `PATCH,
      "/api/v1/agents/agent-one",
      `Assoc [ ("description", `String "an agent") ],
      200 );
    ( `PUT,
      "/api/v1/vaults/vault-one/members/owner@example.com",
      `Assoc [ ("role", `String "admin") ],
      200 );
    (`POST, "/api/v1/vaults/vault-one/services", bearer_service, 201);
    (`PUT, "/api/v1/vaults/vault-one/services/github", bearer_service, 200);
    (`POST, "/api/v1/sessions", `Assoc agent_vault, 201);
    ( `POST,
      "/api/v1/run-tokens",
      `Assoc (("name", `String "laptop") :: agent_vault),
      201 );
    ( `POST,
      "/api/v1/agents/agent-one/tokens",
      `Assoc [ ("name", `String "prod"); ("expires_in_seconds", `Null) ],
      201 );
    (* With the session token that POST /api/v1/sessions made. *)
    ( `POST,
      "/api/v1/session/proposals",
      `Assoc
        [ ("credentials", `List [ `Assoc [ ("key", `String "NEW_KEY") ] ]) ],
      201 );
    ( `PUT,
      "/api/v1/master-password",
      `Assoc
        [ ("current", `String master); ("new", `String "master password 2") ],
      204 );
    (`PATCH, "/api/v1/settings", `Assoc [ ("log_retention_days", `Int 3) ], 200);
    ( `PUT,
      "/api/v1/me/password",
      `Assoc
        [
          ("current", `String owner_password);
          ("new", `String "owner password 2");
        ],
      204 );
  ]

let unknown_field what r =
  let j = expect what 422 r in
  Alcotest.(check string)
    (what ^ ": code") "invalid"
    (to_string (member "error" j));
  to_string (member "message" j)

let unknown_field_tests =
  [
    test "every body refuses an unknown field" (fun env ->
        let* owner = owner_id env in
        let session = ref None in
        Lwt_list.iter_s
          (fun (meth, target, body, ok) ->
            let target =
              String.concat "/"
                (List.map
                   (function "{owner}" -> owner | seg -> seg)
                   (String.split_on_char '/' target))
            in
            let what = Dream.method_to_string meth ^ " " ^ target in
            let auth =
              if target = "/api/v1/session/proposals" then
                Option.map (fun t -> Token t) !session
              else None
            in
            let* r =
              call_json env ?auth meth target ~body:(with_extra body) ()
            in
            Alcotest.(check string)
              what "unknown field: extra" (unknown_field what r);
            let* r = call_json env ?auth meth target ~body () in
            let j = expect what ok r in
            if target = "/api/v1/sessions" then
              session := Some (to_string (member "token" j));
            (* Sessions and run tokens need the agent to have the vault. *)
            if target = "/api/v1/vaults/vault-one/services" then
              let+ r =
                call_json env `PUT "/api/v1/agents/agent-one/vaults/vault-one"
                  ()
              in
              ignore (expect "grant" 204 r)
            else Lwt.return_unit)
          body_routes);
    test "a password login refuses an unknown field" (fun env ->
        let+ r =
          call_json env
            ~auth:(Basic ("owner@example.com", owner_password))
            `POST "/api/v1/tokens"
            ~body:(`Assoc [ ("name", `String "cli"); ("scope", `String "all") ])
            ()
        in
        Alcotest.(check string)
          "message" "unknown field: scope" (unknown_field "basic" r));
    test "a body with a key twice is refused" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "vault-one") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let bearer =
          [ ("type", `String "bearer"); ("token", `String "GITHUB_TOKEN") ]
        in
        let service auth extra =
          `Assoc
            ([
               ("name", `String "github");
               ("host", `String "api.github.com");
               ("auth", `Assoc auth);
             ]
            @ extra)
        in
        Lwt_list.iter_s
          (fun (what, body, key) ->
            let+ r =
              call_json env `POST "/api/v1/vaults/vault-one/services" ~body ()
            in
            Alcotest.(check string)
              what
              ("duplicate field: " ^ key)
              (unknown_field what r))
          [
            ( "top",
              service bearer
                [ ("enabled", `Bool false); ("enabled", `Bool true) ],
              "enabled" );
            ( "auth",
              service (bearer @ [ ("token", `String "OTHER_TOKEN") ]) [],
              "token" );
          ]);
    test "a path prefix with a stray % is refused" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "vault-one") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let service name prefix =
          `Assoc
            [
              ("name", `String name);
              ("host", `String "api.example.com");
              ("path_prefix", `String prefix);
              ("auth", `Assoc [ ("type", `String "none") ]);
            ]
        in
        let post name prefix =
          call_json env `POST "/api/v1/vaults/vault-one/services"
            ~body:(service name prefix) ()
        in
        let* () =
          Lwt_list.iter_s
            (fun prefix ->
              let+ r = post "stray" prefix in
              ignore (expect prefix 422 r))
            [ "/a/%2%45%2%45/"; "/%7%41"; "/x%zz"; "/a%" ]
        in
        let* r = post "encoded" "/a%2f/" in
        let j = expect "encoded" 201 r in
        Alcotest.(check string)
          "normalized" "/a%2F/"
          (to_string (member "path_prefix" j));
        let+ r = call_json env `GET "/api/v1/vaults/vault-one/services" () in
        Alcotest.(check int)
          "listed" 1
          (List.length (items (expect "list" 200 r))));
    test "a service refuses unknown fields in nested objects" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "vault-one") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let* () =
          Lwt_list.iter_s
            (fun key ->
              let+ r =
                call_json env `PUT
                  ("/api/v1/vaults/vault-one/credentials/" ^ key)
                  ~body:(`Assoc [ ("value", `String "secret") ])
                  ()
              in
              ignore (expect key 204 r))
            [ "T"; "U"; "P"; "K" ]
        in
        let service fields =
          match bearer_service with
          | `Assoc kvs ->
              `Assoc
                (List.filter (fun (k, _) -> not (List.mem_assoc k fields)) kvs
                @ fields)
          | j -> j
        in
        let refused =
          [
            ( "bearer",
              service
                [
                  ( "auth",
                    `Assoc
                      [
                        ("type", `String "bearer");
                        ("token", `String "GITHUB_TOKEN");
                        ("username", `String "GITHUB_USER");
                      ] );
                ],
              "username" );
            ( "none",
              service
                [
                  ( "auth",
                    `Assoc
                      [
                        ("type", `String "none");
                        ("token", `String "GITHUB_TOKEN");
                      ] );
                ],
              "token" );
            ( "substitution",
              service
                [
                  ( "substitutions",
                    `List
                      [
                        `Assoc
                          [
                            ("key", `String "GITHUB_TOKEN");
                            ("placeholder", `String "__TOKEN__");
                            ("where", `List [ `String "header" ]);
                          ];
                      ] );
                ],
              "where" );
          ]
        in
        let* () =
          Lwt_list.iter_s
            (fun (what, body, key) ->
              let+ r =
                call_json env `POST "/api/v1/vaults/vault-one/services" ~body ()
              in
              Alcotest.(check string)
                what ("unknown field: " ^ key) (unknown_field what r))
            refused
        in
        (* Each kind of auth, with all of its fields, is still taken. *)
        let auths =
          [
            [ ("type", `String "bearer"); ("token", `String "T") ];
            [
              ("type", `String "basic");
              ("username", `String "U");
              ("password", `String "P");
            ];
            [
              ("type", `String "api_key");
              ("key", `String "K");
              ("header", `String "X-Api-Key");
              ("prefix", `String "");
            ];
            [
              ("type", `String "headers");
              ("headers", `Assoc [ ("X-Token", `String "{{ T }}") ]);
            ];
            [ ("type", `String "none") ];
          ]
        in
        Lwt_list.iteri_s
          (fun i auth ->
            let body =
              `Assoc
                [
                  ("name", `String (Printf.sprintf "service-%d" i));
                  ("host", `String (Printf.sprintf "api%d.example.com" i));
                  ("port", `Int 443);
                  ("path_prefix", `String "/v1");
                  ("auth", `Assoc auth);
                  ( "substitutions",
                    `List
                      [
                        `Assoc
                          [
                            ("key", `String "T");
                            ("placeholder", `String "__T__");
                            ("in", `List [ `String "header" ]);
                          ];
                      ] );
                  ("substitution_headers", `List [ `String "X-Other" ]);
                  ("substitution_query_params", `List []);
                  ("enabled", `Bool true);
                ]
            in
            let+ r =
              call_json env `POST "/api/v1/vaults/vault-one/services" ~body ()
            in
            ignore (expect (Printf.sprintf "auth %d" i) 201 r))
          auths);
  ]

(* The operations of docs/openapi.yaml that take a request body. *)
let openapi_bodies () =
  let lines =
    In_channel.with_open_text "../../docs/openapi.yaml" In_channel.input_lines
  in
  let path = ref "" and op = ref "" and found = ref [] in
  List.iter
    (fun line ->
      let t = String.trim line in
      if String.starts_with ~prefix:"  /" line && String.ends_with ~suffix:":" t
      then path := String.sub t 0 (String.length t - 1)
      else if
        String.starts_with ~prefix:"    " line
        && (not (String.starts_with ~prefix:"     " line))
        && String.ends_with ~suffix:":" t
      then op := String.uppercase_ascii (String.sub t 0 (String.length t - 1))
      else if t = "requestBody:" then found := (!op, !path) :: !found)
    lines;
  List.sort compare !found

let every_body_is_tested =
  Alcotest_lwt.test_case_sync "every request body is tested for unknown fields"
    `Quick (fun () ->
      let tested =
        List.map
          (fun (m, target, _, _) ->
            let m = Dream.method_to_string m in
            ( m,
              List.find
                (fun (rm, p) ->
                  rm = m
                  &&
                  let segs s = String.split_on_char '/' s in
                  List.length (segs p) = List.length (segs target)
                  && List.for_all2
                       (fun a b ->
                         a = b || (String.length a > 0 && a.[0] = '{'))
                       (segs p) (segs target))
                Api.routes
              |> snd ))
          body_routes
      in
      Alcotest.(check (list (pair string string)))
        "operations" (openapi_bodies ())
        (List.sort_uniq compare tested))

(* Every route is in docs/openapi.yaml, and every operation there is a route. *)
let openapi_paths () =
  let lines =
    In_channel.with_open_text "../../docs/openapi.yaml" In_channel.input_lines
  in
  let in_paths = ref false and current = ref None and ops = ref [] in
  List.iter
    (fun line ->
      let indent =
        let rec count i =
          if i < String.length line && line.[i] = ' ' then count (i + 1) else i
        in
        count 0
      in
      let t = String.trim line in
      if indent = 0 && t <> "" then in_paths := t = "paths:"
      else if !in_paths && indent = 2 && String.ends_with ~suffix:":" t then
        current := Some (String.sub t 0 (String.length t - 1))
      else if !in_paths && indent = 4 then
        match (!current, String.lowercase_ascii t) with
        | Some p, ("get:" | "post:" | "put:" | "patch:" | "delete:") ->
            ops :=
              (String.uppercase_ascii (String.sub t 0 (String.length t - 1)), p)
              :: !ops
        | _ -> ())
    lines;
  List.sort compare !ops

let openapi =
  Alcotest_lwt.test_case_sync "routes and docs/openapi.yaml agree" `Quick
    (fun () ->
      Alcotest.(check (list (pair string string)))
        "operations"
        (List.sort compare Api.routes)
        (openapi_paths ()))

(* The Web UI, through the handler that serves both. *)

module Ui = Keystile_web.Ui
module Web = Keystile_web.Web

type page = {
  hx_redirect : string option;
  status : int;
  location : string option;
  cookie : string option;
  set_cookies : string list;
  frame_headers : string option * string option;
      (** [X-Frame-Options] and [Content-Security-Policy]. *)
  text : string;
}

(* The passwords of the UI sessions that [ui] logged in, so that it can
   confirm a sensitive action as the user would. *)
let session_passwords : (string, string) Hashtbl.t = Hashtbl.create 16

(* The key of the action that a confirmation page holds. *)
let reauth_key text =
  let prefix = "name=\"reauth\" value=\"" in
  let n = String.length prefix in
  let rec go i =
    if i + n > String.length text then None
    else if String.sub text i n = prefix then
      let j = String.index_from text (i + n) '"' in
      Some (String.sub text (i + n) (j - i - n))
    else go (i + 1)
  in
  go 0

(* A request to the UI. A sensitive action is confirmed with the password
   that the session logged in with, unless [~confirm:false]. *)
let rec ui ?(api_of = Fun.id) ?(extra = []) ?client ?(confirm = true) env
    ?session ?lang ?theme ?csrf meth target ?form () =
  let cookies =
    (match session with Some s -> [ Ui.cookie_name ^ "=" ^ s ] | None -> [])
    @ (match lang with Some l -> [ Ui.lang_cookie ^ "=" ^ l ] | None -> [])
    @ match theme with Some t -> [ Ui.theme_cookie ^ "=" ^ t ] | None -> []
  in
  let headers =
    extra
    @ (match cookies with
      | [] -> []
      | l -> [ ("Cookie", String.concat "; " l) ])
    @ (match csrf with Some c -> [ ("X-CSRF-Token", c) ] | None -> [])
    @
    match form with
    | Some _ -> [ ("Content-Type", "application/x-www-form-urlencoded") ]
    | None -> []
  in
  let body =
    match form with Some f -> Dream.to_form_urlencoded f | None -> ""
  in
  let req = Dream.request ~method_:meth ~target ~headers body in
  Option.iter (Dream.set_client req) client;
  let* resp = Web.handler (api_of env.api) req in
  let* text = Dream.body resp in
  let cookie =
    List.find_map
      (fun v ->
        let prefix = Ui.cookie_name ^ "=" in
        if String.starts_with ~prefix v then
          let v =
            String.sub v (String.length prefix)
              (String.length v - String.length prefix)
          in
          Some (List.hd (String.split_on_char ';' v))
        else None)
      (Dream.headers resp "Set-Cookie")
  in
  (match (target, form, cookie) with
  | "/login", Some f, Some c when List.mem_assoc "password" f ->
      Hashtbl.replace session_passwords c (List.assoc "password" f)
  | _ -> ());
  let password = Option.bind session (Hashtbl.find_opt session_passwords) in
  match (confirm, reauth_key text, password) with
  | true, Some key, Some password when meth = `POST ->
      ui ~api_of ~extra ?client ~confirm:false env ?session ?lang ?theme ?csrf
        `POST "/reauth"
        ~form:[ ("reauth", key); ("password", password) ]
        ()
  | _ ->
      Lwt.return
        {
          status = Dream.status_to_int (Dream.status resp);
          hx_redirect = Dream.header resp "HX-Redirect";
          location = Dream.header resp "Location";
          cookie;
          set_cookies = Dream.headers resp "Set-Cookie";
          frame_headers =
            ( Dream.header resp "X-Frame-Options",
              Dream.header resp "Content-Security-Policy" );
          text;
        }

let contains text sub =
  let n = String.length sub in
  let rec go i =
    i + n <= String.length text && (String.sub text i n = sub || go (i + 1))
  in
  go 0

let count_of text sub =
  let n = String.length sub in
  let rec go i acc =
    if i + n > String.length text then acc
    else if String.sub text i n = sub then go (i + n) (acc + 1)
    else go (i + 1) acc
  in
  go 0 0

(* A page that shows a new token once: only in its copy field, and the
   commands read it with read -rs, alone in its block, so that it stays out
   of the shell's history. Pasted with the next line, read would take that
   line as the token, and the token would then run as a command. *)
let check_token_read_alone p ~prefix ~var =
  Alcotest.(check int) "the token is shown once" 1 (count_of p prefix);
  let line = Printf.sprintf "<pre id=\"read\">read -rs %s</pre>" var in
  if not (contains p line) then Alcotest.failf "no %s in the page" line

(* Where [sub] starts in [text], from [i]. *)
let find_from text i sub =
  let n = String.length sub in
  let rec go i =
    if i + n > String.length text then Alcotest.failf "no %S in the page" sub
    else if String.sub text i n = sub then i
    else go (i + 1)
  in
  go i

let check_contains what text sub =
  if not (contains text sub) then
    Alcotest.failf "%s: no %S in the page" what sub

let log_in_with env password =
  let+ p =
    ui env `POST "/login"
      ~form:[ ("email", "owner@example.com"); ("password", password) ]
      ()
  in
  let s = Option.get p.cookie in
  (s, Ui.csrf_of_token s)

let log_in env =
  let+ p =
    ui env `POST "/login"
      ~form:[ ("email", "owner@example.com"); ("password", owner_password) ]
      ()
  in
  Alcotest.(check int) "login status" 303 p.status;
  Alcotest.(check (option string)) "login location" (Some "/vaults") p.location;
  let s = Option.get p.cookie in
  (s, Ui.csrf_of_token s)

module I18n = Keystile_web.I18n

let lang =
  Alcotest.testable
    (fun ppf l -> Format.pp_print_string ppf (I18n.code l))
    ( = )

let i18n_tests =
  [
    Alcotest_lwt.test_case_sync "Accept-Language" `Quick (fun () ->
        List.iter
          (fun (header, expected) ->
            Alcotest.(check (option lang))
              header expected
              (I18n.of_accept_language header))
          [
            ("ja", Some I18n.Ja);
            ("ja-JP,ja;q=0.9,en-US;q=0.8,en;q=0.7", Some I18n.Ja);
            ("en-US,en;q=0.9,ja;q=0.8", Some I18n.En);
            ("fr-FR, ja;q=0.5, en;q=0.4", Some I18n.Ja);
            ("en;q=0.3, JA;q=0.6", Some I18n.Ja);
            ("ja;q=0, en;q=0.1", Some I18n.En);
            ("en;q=0.5, ja;q=0.5", Some I18n.En);
            ("ja;q=nope", None);
            ("fr, de", None);
            ("*", None);
            ("", None);
          ]);
    Alcotest_lwt.test_case_sync "the cookie, then Accept-Language, then English"
      `Quick (fun () ->
        let check what expected cookie accept_language =
          Alcotest.(check lang)
            what expected
            (I18n.choose ~cookie ~accept_language)
        in
        check "cookie" I18n.En (Some "en") (Some "ja");
        check "cookie ja" I18n.Ja (Some "ja") None;
        check "unknown cookie" I18n.Ja (Some "fr") (Some "ja-JP");
        check "header" I18n.Ja None (Some "ja");
        check "unknown header" I18n.En None (Some "fr");
        check "nothing" I18n.En None None);
    Alcotest_lwt.test_case_sync "the switch returns only to this site" `Quick
      (fun () ->
        List.iter
          (fun (next, expected) ->
            Alcotest.(check string) next expected (Ui.safe_next next))
          [
            ("/vaults", "/vaults");
            ( "/vaults/prod/log?service=github",
              "/vaults/prod/log?service=github" );
            ("/", "/");
            ("", "/");
            ("vaults", "/");
            ("//evil.example", "/");
            ("/\\evil.example", "/");
            ("/vaults\\..\\x", "/");
            ("https://evil.example/", "/");
            ("javascript:alert(1)", "/");
            ("/vaults\r\nSet-Cookie: x=y", "/");
            ("/vaults x", "/");
          ]);
  ]

let ui_tests =
  [
    test "a wrong password is refused, then logging in works" (fun env ->
        let* p =
          ui env `POST "/login"
            ~form:
              [ ("email", "owner@example.com"); ("password", "wrong password") ]
            ()
        in
        Alcotest.(check int) "wrong" 401 p.status;
        Alcotest.(check (option string)) "no cookie" None p.cookie;
        let* session, _ = log_in env in
        let+ p = ui env ~session `GET "/vaults" () in
        Alcotest.(check int) "vaults" 200 p.status;
        check_contains "vaults" p.text "Add vault");
    test "the bar shows the logo, named keystile once" (fun env ->
        let occurrences text sub =
          let n = String.length sub in
          let rec go i acc =
            if i + n > String.length text then acc
            else if String.sub text i n = sub then go (i + n) (acc + 1)
            else go (i + 1) acc
          in
          go 0 0
        in
        let check_logo what text =
          let once sub =
            Alcotest.(check int) (what ^ ": " ^ sub) 1 (occurrences text sub)
          in
          once "class=\"keystile-logo\"";
          once "aria-label=\"keystile\"";
          once "<a class=\"brand\" href=\"/vaults\"><svg ";
          once "</svg></a>";
          (* The svg is the link's only name: an image named keystile, not
             hidden. *)
          let find sub from =
            let n = String.length sub in
            let rec go i =
              if String.sub text i n = sub then i else go (i + 1)
            in
            go from
          in
          let svg_tag =
            let s = find "<svg " (find "<a class=\"brand\"" 0) in
            String.sub text s (String.index_from text s '>' - s)
          in
          check_contains (what ^ ": role") svg_tag "role=\"img\"";
          check_contains (what ^ ": label") svg_tag "aria-label=\"keystile\"";
          Alcotest.(check int)
            (what ^ ": not hidden") 0
            (occurrences svg_tag "aria-hidden");
          Alcotest.(check int)
            (what ^ ": no title in the logo")
            0
            (occurrences text "<title>keystile</title>")
        in
        let* p = ui env `GET "/login" () in
        check_logo "login" p.text;
        let* session, _ = log_in env in
        let+ p = ui env ~session `GET "/vaults" () in
        check_logo "vaults" p.text);
    test "pages need a session" (fun env ->
        let* p = ui env `GET "/vaults" () in
        Alcotest.(check int) "redirect" 303 p.status;
        Alcotest.(check (option string)) "to login" (Some "/login") p.location;
        let+ p = ui env ~session:"ks_ui_nothing" `GET "/agents" () in
        Alcotest.(check (option string)) "unknown" (Some "/login") p.location);
    test "a POST needs the CSRF token" (fun env ->
        let* session, csrf = log_in env in
        let* p =
          ui env ~session `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny") ]
            ()
        in
        Alcotest.(check int) "no token" 403 p.status;
        let* p =
          ui env ~session `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny"); ("csrf", "x") ]
            ()
        in
        Alcotest.(check int) "wrong token" 403 p.status;
        let* p =
          ui env ~session `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny"); ("csrf", csrf) ]
            ()
        in
        Alcotest.(check int) "form field" 303 p.status;
        let+ p =
          ui env ~session ~csrf `POST "/vaults"
            ~form:[ ("name", "staging"); ("policy", "passthrough") ]
            ()
        in
        Alcotest.(check int) "header" 303 p.status);
    test "a vault set up through the forms works with the API" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* p =
          post "/vaults/prod/credentials"
            [ ("key", "GITHUB_TOKEN"); ("value", "ghp_secret") ]
        in
        Alcotest.(check int) "credential" 303 p.status;
        let* p =
          post "/vaults/prod/services"
            [
              ("name", "github");
              ("host", "api.github.com");
              ("port", "");
              ("path_prefix", "");
              ("enabled", "on");
              ("auth_type", "bearer");
              ("bearer_token", "GITHUB_TOKEN");
              ("basic_username", "GITHUB_TOKEN");
              ("api_key", "GITHUB_TOKEN");
              ("api_header", "Authorization");
              ("api_prefix", "");
              ("headers", "");
              ("substitutions", "GITHUB_TOKEN __gh__ query,header");
              ("substitution_headers", "Authorization, X-Gh");
              ("substitution_query_params", "token");
            ]
        in
        Alcotest.(check int) "service" 303 p.status;
        let* p =
          post "/vaults/prod/services"
            [
              ("name", "bad");
              ("host", "x.example.com");
              ("auth_type", "bearer");
              ("bearer_token", "MISSING");
            ]
        in
        Alcotest.(check int) "an unknown credential is shown" 200 p.status;
        check_contains "error" p.text "class=\"error\"";
        let* j = call_json env `GET "/api/v1/vaults/prod/services/github" () in
        let j = expect "service" 200 j in
        Alcotest.(check string)
          "auth" "bearer"
          (to_string (member "type" (member "auth" j)));
        Alcotest.(check int)
          "substitutions" 1
          (List.length (Yojson.Safe.Util.to_list (member "substitutions" j)));
        Alcotest.(check (list string))
          "substitution headers"
          [ "Authorization"; "X-Gh" ]
          Yojson.Safe.Util.(
            List.map to_string (to_list (member "substitution_headers" j)));
        Alcotest.(check (list string))
          "substitution query parameters" [ "token" ]
          Yojson.Safe.Util.(
            List.map to_string (to_list (member "substitution_query_params" j)));
        let* p = post "/vaults/prod/services/github/toggle" [] in
        Alcotest.(check int) "toggle" 303 p.status;
        let* j = call_json env `GET "/api/v1/vaults/prod/services/github" () in
        Alcotest.(check bool)
          "disabled" false
          (Yojson.Safe.Util.to_bool (member "enabled" (expect "service" 200 j)));
        let* p = ui env ~session `GET "/vaults/prod/services/github/edit" () in
        check_contains "edit" p.text "__gh__ query,header";
        check_contains "edit headers" p.text "value=\"Authorization, X-Gh\"";
        let* vault = Lwt.map Result.get_ok (Store.get_vault env.store "prod") in
        let* c =
          Store.get_credential_ciphertext env.store ~vault_id:vault.id
            ~key:"GITHUB_TOKEN"
        in
        let c = Option.get (Result.get_ok c) in
        Alcotest.(check (result string string))
          "sealed" (Ok "ghp_secret")
          (Crypto.open_ env.api.dek
             ~context:
               (Store.credential_context ~vault_id:vault.id ~key:"GITHUB_TOKEN")
             c);
        let+ p = ui env ~session `GET "/vaults/prod/credentials" () in
        if contains p.text "ghp_secret" then Alcotest.fail "the value is shown");
    test "a session's label on the agent's page and in the log" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let* a = Lwt.map Result.get_ok (Store.get_agent env.store "claude") in
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "prod") in
        let now = Ptime_clock.now () in
        let* owner = owner_id env in
        let* s =
          Store.create_session env.store ~label:"job-42" ~agent_id:a.id
            ~vault_id:v.id ~token_hash:"h" ~created_by:(Some owner) ~now
            ~expires_at:
              (Option.get (Ptime.add_span now (Ptime.Span.of_int_s 60)))
        in
        let s = Result.get_ok s in
        let* p = ui env ~session `GET "/agents/claude" () in
        check_contains "session" p.text "job-42";
        let entry session_label : Store.log_entry =
          {
            log_id = 0;
            time = now;
            vault_id = v.id;
            agent_name = "claude";
            session_id = Some s.id;
            session_label;
            meth = "GET";
            scheme = "https";
            host = (if session_label = None then "other.test" else "job.test");
            port = 443;
            path = "/";
            service_name = None;
            decision = "denied";
            credential_keys = [];
            status = 403;
            upstream_status = None;
            error = None;
            duration_ms = 1;
            request_bytes = 0;
            response_bytes = 0;
            agent_token_id = None;
            agent_token_name = None;
          }
        in
        let* _ = Store.insert_log env.store (entry (Some "job-42")) in
        let* _ = Store.insert_log env.store (entry None) in
        let+ p = ui env ~session `GET "/vaults/prod/log?label=job-42" () in
        check_contains "label" p.text "job-42";
        check_contains "its row" p.text "job.test";
        if contains p.text "other.test" then
          Alcotest.fail "a row of another session is shown");
    test "an agent session is shown once" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* p = post "/agents" [ ("name", "claude"); ("description", "") ] in
        Alcotest.(check (option string))
          "agent" (Some "/agents/claude") p.location;
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let* p =
          post "/agents/claude/sessions" [ ("vault", "prod"); ("hours", "1") ]
        in
        Alcotest.(check int) "session" 200 p.status;
        check_token_read_alone p.text ~prefix:"ks_sess_" ~var:"SESSION_TOKEN";
        check_contains "proxy" p.text "${SESSION_TOKEN}:prod@127.0.0.1:14322";
        (* The same variables as keystile run --print-env. *)
        List.iter
          (fun line -> check_contains line p.text line)
          [
            "export https_proxy=";
            "export NO_PROXY=localhost,127.0.0.1,::1";
            "export NODE_USE_ENV_PROXY=1";
            "export SSL_CERT_FILE=/path/to/keystile-ca.pem";
            "export NIX_SSL_CERT_FILE=/path/to/keystile-ca.pem";
            "export NODE_EXTRA_CA_CERTS=/path/to/keystile-ca.pem";
            "export REQUESTS_CA_BUNDLE=/path/to/keystile-ca.pem";
            "export CURL_CA_BUNDLE=/path/to/keystile-ca.pem";
            "export GIT_SSL_CAINFO=/path/to/keystile-ca.pem";
            "export DENO_CERT=/path/to/keystile-ca.pem";
          ];
        let* p = ui env ~session `GET "/agents/claude" () in
        if contains p.text "ks_sess_" then
          Alcotest.fail "the token is shown again";
        let* sessions =
          Store.list_sessions env.store ~now:(Ptime_clock.now ()) ()
        in
        Alcotest.(check int) "active" 1 (List.length (Result.get_ok sessions));
        let* p = ui env ~session `GET "/vaults/prod/log/rows" () in
        Alcotest.(check int) "log rows" 200 p.status;
        let* p = post "/vaults/prod/agents/claude/delete" [] in
        Alcotest.(check int) "remove access" 303 p.status;
        let* sessions =
          Store.list_sessions env.store ~now:(Ptime_clock.now ()) ()
        in
        Alcotest.(check int)
          "revoked with the access" 0
          (List.length (Result.get_ok sessions));
        let+ vs =
          let* a = Lwt.map Result.get_ok (Store.get_agent env.store "claude") in
          Store.agent_vaults env.store ~agent_id:a.id
        in
        Alcotest.(check int) "no access" 0 (List.length (Result.get_ok vs)));
    test "a run token is made and revoked on the agent's page" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let* p =
          post "/agents/claude/run-tokens"
            [ ("name", "laptop"); ("vault", "prod") ]
        in
        Alcotest.(check int) "created" 200 p.status;
        check_token_read_alone p.text ~prefix:"ks_run_" ~var:"RUN_TOKEN";
        check_contains "command" p.text "KEYSTILE_TOKEN=$RUN_TOKEN keystile run";
        let* p = ui env ~session `GET "/agents/claude" () in
        if contains p.text "ks_run_" then
          Alcotest.fail "the token is shown again";
        check_contains "listed" p.text "laptop";
        let* tokens = Store.list_run_tokens env.store () in
        let r = List.hd (Result.get_ok tokens) in
        Alcotest.(check string) "vault" "prod" r.vault_name;
        let* p =
          post (Printf.sprintf "/agents/claude/run-tokens/%s/delete" r.id) []
        in
        Alcotest.(check int) "revoked" 303 p.status;
        let+ tokens = Store.list_run_tokens env.store () in
        Alcotest.(check int) "none left" 0 (List.length (Result.get_ok tokens)));
    test "logging out and idling end the session" (fun env ->
        let* session, csrf = log_in env in
        let later () =
          Option.get
            (Ptime.add_span (Ptime_clock.now ())
               (Ptime.Span.of_int_s (13 * 3600)))
        in
        let* p =
          ui env
            ~api_of:(fun a -> { a with now = later })
            ~session `GET "/vaults" ()
        in
        Alcotest.(check (option string)) "idle" (Some "/login") p.location;
        let* session, csrf' = log_in env in
        ignore csrf;
        let* p = ui env ~session ~csrf:csrf' `POST "/logout" ~form:[] () in
        Alcotest.(check (option string)) "logout" (Some "/login") p.location;
        let+ p = ui env ~session `GET "/vaults" () in
        Alcotest.(check (option string)) "gone" (Some "/login") p.location);
    test "failed logins from one address are limited across connections"
      (fun env ->
        let attempt i email password =
          ui env
            ~client:(Printf.sprintf "203.0.113.5:%d" (40000 + i))
            `POST "/login"
            ~form:[ ("email", email); ("password", password) ]
            ()
        in
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let+ p =
                attempt i
                  (Printf.sprintf "user%d@example.com" i)
                  "wrong password"
              in
              Alcotest.(check int) "wrong" 401 p.status)
            [ 1; 2; 3; 4; 5 ]
        in
        let* p = attempt 7 "owner@example.com" owner_password in
        Alcotest.(check int) "the owner is not blocked" 303 p.status;
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let+ p = attempt i "owner@example.com" "wrong password" in
              Alcotest.(check int) "wrong" 401 p.status)
            [ 1; 2; 3; 4; 5 ]
        in
        let* p = attempt 6 "owner@example.com" owner_password in
        Alcotest.(check int) "blocked" 429 p.status;
        let+ p =
          ui env ~client:"198.51.100.7:40000" `POST "/login"
            ~form:
              [ ("email", "owner@example.com"); ("password", owner_password) ]
            ()
        in
        Alcotest.(check int) "another address" 303 p.status);
    test "a large login form is refused before it is read" (fun env ->
        let login headers body =
          let req =
            Dream.request ~method_:`POST ~target:"/login" ~headers body
          in
          let* resp = Web.handler env.api req in
          Lwt.return (Dream.status_to_int (Dream.status resp), resp)
        in
        let form = "email=owner%40example.com&password=x" in
        let* status, resp =
          login
            [
              ("Content-Type", "application/x-www-form-urlencoded");
              ("Content-Length", "1000000000");
            ]
            form
        in
        Alcotest.(check int) "length over the limit" 413 status;
        Alcotest.(check (option string))
          "closed" (Some "close")
          (Dream.header resp "Connection");
        let+ status, _ =
          login
            [ ("Content-Type", "application/x-www-form-urlencoded") ]
            (form ^ String.make (Keystile_web.Body_limit.form_limit + 1) 'x')
        in
        Alcotest.(check int) "chunked over the limit" 413 status);
    test "a failed service form keeps what was typed" (fun env ->
        let* session, csrf = log_in env in
        let* _ =
          ui env ~session ~csrf `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny") ]
            ()
        in
        let+ p =
          ui env ~session ~csrf `POST "/vaults/prod/services"
            ~form:
              [
                ("name", "kept");
                ("host", "keep.example.com");
                ("auth_type", "bearer");
                ("bearer_token", "MISSING");
                ("substitutions", "MISSING __m__ query");
              ]
            ()
        in
        check_contains "error" p.text "class=\"error\"";
        check_contains "host" p.text "value=\"keep.example.com\"";
        check_contains "missing key stays" p.text "value=\"MISSING\" selected";
        check_contains "substitutions" p.text "MISSING __m__ query");
    test "a service that names no headers: refused, an older one kept"
      (fun env ->
        let* session, csrf = log_in env in
        let post ?lang target form =
          ui env ~session ~csrf ?lang `POST target ~form ()
        in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ =
          post "/vaults/prod/credentials" [ ("key", "T"); ("value", "v") ]
        in
        let form =
          [
            ("name", "unnamed");
            ("host", "unnamed.example.com");
            ("auth_type", "none");
            ("substitutions", "T __t__");
          ]
        in
        let* p = post "/vaults/prod/services" form in
        Alcotest.(check int) "shown again" 200 p.status;
        check_contains "en" p.text
          "The substitution T replaces in headers: name them in “Headers to \
           replace in”.";
        let* p = post ~lang:"ja" "/vaults/prod/services" form in
        check_contains "ja" p.text
          "置き換え T はヘッダーで置き換えます。「置き換えるヘッダー」にヘッダー名を書いてください。";
        let* p =
          post "/vaults/prod/services"
            (form @ [ ("substitution_headers", "X-Key") ])
        in
        Alcotest.(check int) "named" 303 p.status;
        (* A row from before the check, as the migration of an older
           database leaves it: in headers, naming none. It still loads and
           still turns off and on. *)
        let* vault = Lwt.map Result.get_ok (Store.get_vault env.store "prod") in
        let old =
          Result.get_ok
            (Keystile_core.Service.make ~name:"older" ~host:"older.example.com"
               ~auth:Keystile_core.Auth.No_auth
               ~substitutions:
                 [
                   Result.get_ok
                     (Keystile_core.Substitution.make ~key:"T"
                        ~placeholder:"__o__" ());
                 ]
               ~substitution_headers:[] ~substitution_query_params:[] ())
        in
        let* r = Store.create_service env.store ~vault_id:vault.id old in
        Alcotest.(check bool) "stored" true (Result.is_ok r);
        let* p = ui env ~session `GET "/vaults/prod/services" () in
        check_contains "listed" p.text "older.example.com";
        let* r = call_json env `GET "/api/v1/vaults/prod/services/older" () in
        let _ = expect "read" 200 r in
        let* p = post "/vaults/prod/services/older/toggle" [] in
        Alcotest.(check int) "off" 303 p.status;
        let* r = call_json env `GET "/api/v1/vaults/prod/services/older" () in
        Alcotest.(check bool)
          "disabled" false
          (Yojson.Safe.Util.to_bool (member "enabled" (expect "off" 200 r)));
        let* p = post "/vaults/prod/services/older/toggle" [] in
        Alcotest.(check int) "on" 303 p.status;
        let+ r = call_json env `GET "/api/v1/vaults/prod/services/older" () in
        Alcotest.(check bool)
          "enabled" true
          (Yojson.Safe.Util.to_bool (member "enabled" (expect "on" 200 r))));
    test "an owner cannot delete themselves" (fun env ->
        let* session, csrf = log_in env in
        let* u =
          Lwt.map
            (fun r -> Option.get (Result.get_ok r))
            (Store.find_user_by_email env.store "owner@example.com")
        in
        let+ p =
          ui env ~session ~csrf `POST
            (Printf.sprintf "/users/%s/delete" u.id)
            ~form:[] ()
        in
        check_contains "refused" p.text "cannot delete yourself");
    test "polling does not keep a session alive" (fun env ->
        let* session, _ = log_in env in
        let at hours () =
          Option.get
            (Ptime.add_span (Ptime_clock.now ())
               (Ptime.Span.of_int_s (hours * 3600)))
        in
        let poll = [ ("HX-Request", "true") ] in
        let* p =
          ui env
            ~api_of:(fun a -> { a with now = at 11 })
            ~extra:poll ~session `GET "/vaults/prod/log/rows" ()
        in
        Alcotest.(check bool) "polled" true (p.hx_redirect = None);
        let* p =
          ui env
            ~api_of:(fun a -> { a with now = at 13 })
            ~extra:poll ~session `GET "/vaults" ()
        in
        Alcotest.(check (option string))
          "htmx is sent to the login" (Some "/login") p.hx_redirect;
        let+ p =
          ui env
            ~api_of:(fun a -> { a with now = at 13 })
            ~session `GET "/vaults" ()
        in
        Alcotest.(check (option string)) "idle" (Some "/login") p.location);
    test "behind a TLS reverse proxy the cookie is Secure" (fun env ->
        let api = { env.api with secure_cookies = true } in
        let form =
          Dream.to_form_urlencoded
            [ ("email", "owner@example.com"); ("password", owner_password) ]
        in
        let req =
          Dream.request ~method_:`POST ~target:"/login"
            ~headers:[ ("Content-Type", "application/x-www-form-urlencoded") ]
            form
        in
        let* resp = Web.handler api req in
        let set_cookie =
          List.find
            (fun v -> contains v Ui.cookie_name)
            (Dream.headers resp "Set-Cookie")
        in
        check_contains "prefix" set_cookie ("__Host-" ^ Ui.cookie_name ^ "=");
        check_contains "secure" set_cookie "Secure";
        let cookie = List.hd (String.split_on_char ';' set_cookie) in
        let req =
          Dream.request ~method_:`GET ~target:"/vaults"
            ~headers:[ ("Cookie", cookie) ]
            ""
        in
        let+ resp = Web.handler api req in
        Alcotest.(check int)
          "logged in" 200
          (Dream.status_to_int (Dream.status resp)));
    test "the switch sets a cookie and goes back" (fun env ->
        let* p =
          ui env `GET
            ("/lang/ja?next="
            ^ Dream.to_percent_encoded "/vaults/prod/log?service=github")
            ()
        in
        Alcotest.(check int) "status" 303 p.status;
        Alcotest.(check (option string))
          "back" (Some "/vaults/prod/log?service=github") p.location;
        let c =
          List.find
            (fun v -> String.starts_with ~prefix:(Ui.lang_cookie ^ "=ja") v)
            p.set_cookies
        in
        List.iter
          (check_contains "cookie" c)
          [ "Path=/"; "HttpOnly"; "SameSite=Lax" ];
        let* p = ui env `GET "/lang/en?next=//evil.example/x" () in
        Alcotest.(check (option string)) "another site" (Some "/") p.location;
        let* p = ui env `GET "/lang/en?next=https://evil.example/" () in
        Alcotest.(check (option string)) "a URL" (Some "/") p.location;
        let* p = ui env `GET "/lang/en" () in
        Alcotest.(check (option string)) "no next" (Some "/") p.location;
        let+ p = ui env `GET "/lang/fr?next=/vaults" () in
        Alcotest.(check int) "unknown language" 404 p.status;
        Alcotest.(check (list string)) "no cookie" [] p.set_cookies);
    test "the theme follows the cookie, and auto drops it" (fun env ->
        let* p = ui env `GET "/theme/dark?next=/vaults" () in
        Alcotest.(check int) "status" 303 p.status;
        Alcotest.(check (option string)) "back" (Some "/vaults") p.location;
        let c =
          List.find
            (fun v -> String.starts_with ~prefix:(Ui.theme_cookie ^ "=dark") v)
            p.set_cookies
        in
        List.iter
          (check_contains "cookie" c)
          [ "Path=/"; "HttpOnly"; "SameSite=Lax" ];
        let* p = ui env `GET "/theme/auto?next=/vaults" () in
        Alcotest.(check int) "auto" 303 p.status;
        (match
           List.find_opt
             (fun v -> String.starts_with ~prefix:(Ui.theme_cookie ^ "=") v)
             p.set_cookies
         with
        | Some c ->
            (* An empty value that has expired. *)
            check_contains "dropped" c (Ui.theme_cookie ^ "=;");
            check_contains "expired" c "Expires="
        | None -> Alcotest.fail "auto keeps the cookie");
        let* p = ui env `GET "/theme/blue?next=/vaults" () in
        Alcotest.(check int) "unknown theme" 404 p.status;
        Alcotest.(check (list string)) "no cookie" [] p.set_cookies;
        let* p = ui env `GET "/login" () in
        if contains p.text "data-theme=" then
          Alcotest.fail "no cookie: the page follows the OS";
        check_contains "switch" p.text "href=\"/theme/dark?next=/login\"";
        let* p = ui env ~theme:"dark" `GET "/login" () in
        check_contains "dark" p.text "<html lang=\"en\" data-theme=\"dark\">";
        let* session, _ = log_in env in
        let+ p = ui env ~session ~theme:"light" `GET "/vaults" () in
        check_contains "light" p.text "data-theme=\"light\"";
        check_contains "account menu" p.text "href=\"/theme/auto?next=/vaults\"");
    test "the vault switch keeps the tab" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/vaults" [ ("name", "staging"); ("policy", "deny") ] in
        let+ p = ui env ~session `GET "/vaults/prod/credentials" () in
        check_contains "other vault" p.text
          "href=\"/vaults/staging/credentials\"";
        check_contains "this vault" p.text "href=\"/vaults/prod/credentials\"";
        check_contains "all vaults" p.text "href=\"/vaults\"");
    test "a service shows its port only when it has one" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let service name host port =
          post "/vaults/prod/services"
            [
              ("name", name);
              ("host", host);
              ("port", port);
              ("path_prefix", "");
              ("enabled", "on");
              ("auth_type", "none");
            ]
        in
        let* _ = service "github" "api.github.com" "" in
        let* _ = service "registry" "registry.example.com" "8443" in
        let check_page code =
          let+ p = ui env ~session ~lang:code `GET "/vaults/prod/services" () in
          check_contains code p.text "api.github.com<wbr";
          check_contains code p.text "registry.example.com:8443<wbr";
          List.iter
            (fun word ->
              if contains p.text word then
                Alcotest.failf "%s: %S in the page" code word)
            [ "api.github.com:"; ">any<"; "すべて" ]
        in
        let* () = check_page "en" in
        check_page "ja");
    test "the menu button and the confirmation have names" (fun env ->
        let* session, _ = log_in env in
        let+ p = ui env ~session `GET "/vaults" () in
        let checkbox =
          let start =
            find_from p.text 0 "<input type=\"checkbox\" id=\"nav-open\""
          in
          String.sub p.text start (String.index_from p.text start '>' - start)
        in
        check_contains "named" checkbox "aria-label=";
        List.iter
          (fun attr ->
            if contains checkbox attr then
              Alcotest.failf "the menu checkbox has %s" attr)
          [ "tabindex"; "aria-hidden" ];
        check_contains "dialog" p.text "aria-labelledby=\"confirm-q\"";
        check_contains "question" p.text "id=\"confirm-q\"");
    test "forms after an error, hints and section titles" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* p = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        check_contains "vault form" p.text "<div class=\"error\"";
        check_contains "cancel to the page" p.text
          "<a class=\"btn\" href=\"/vaults\">";
        check_contains "hint" p.text "aria-describedby=\"v-name-hint\"";
        check_contains "hint id" p.text "id=\"v-name-hint\"";
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let* p =
          post "/agents/claude/run-tokens" [ ("name", ""); ("vault", "prod") ]
        in
        check_contains "run token form" p.text
          "<a class=\"btn\" href=\"/agents/claude\">";
        check_contains "section title" p.text "<div class=\"box-head\"><h2>";
        check_contains "a link in the strip" p.text "<a class=\"head-action\"";
        check_contains "the link is outside the title" p.text
          "</h2><a class=\"head-action\"";
        Lwt.return_unit);
    test "token lists show when each was made, and secrets stay out of history"
      (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let no_history what (p : page) =
          check_contains what p.text "hx-history=\"false\""
        in
        let* p =
          post "/agents/claude/run-tokens"
            [ ("name", "laptop"); ("vault", "prod") ]
        in
        no_history "run token" p;
        let* p = post "/account/tokens" [ ("name", "ci") ] in
        no_history "api token" p;
        (* No sessions yet: the Created heading is the run tokens'. *)
        let* p = ui env ~session `GET "/agents/claude" () in
        check_contains "run tokens" p.text ">Created<";
        check_contains "run token time" p.text "datetime=\"";
        let* p = ui env ~session `GET "/account" () in
        check_contains "api tokens" p.text ">Created<";
        check_contains "api token time" p.text "datetime=\"";
        let+ p =
          post "/agents/claude/sessions" [ ("vault", "prod"); ("hours", "1") ]
        in
        no_history "session" p);
    test "the vault switch shows long names whole in a title" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/vaults" [ ("name", "staging"); ("policy", "deny") ] in
        let+ p = ui env ~session `GET "/vaults/prod/services" () in
        check_contains "title" p.text
          "<a href=\"/vaults/staging/services\" \
           title=\"staging\"><span>staging</span></a>");
    test "the password forms say what a change leaves as it was" (fun env ->
        let* session, _ = log_in env in
        let* p = ui env ~session `GET "/account" () in
        check_contains "tokens stay" p.text "Tokens of every kind stay valid";
        let* p = ui env ~session ~lang:"ja" `GET "/account" () in
        check_contains "tokens stay ja" p.text "トークンはどれも使えるまま";
        let* p = ui env ~session `GET "/settings" () in
        check_contains "update the file" p.text
          "update the file, secret or variable";
        let+ p = ui env ~session ~lang:"ja" `GET "/settings" () in
        check_contains "update the file ja" p.text "ファイルや secret、環境変数も新しいもの");
    test "the login page follows the cookie, then Accept-Language" (fun env ->
        let accept l = [ ("Accept-Language", l) ] in
        let check what p code word =
          Alcotest.(check int) what 200 p.status;
          check_contains what p.text (Printf.sprintf "<html lang=\"%s\">" code);
          check_contains what p.text word
        in
        let* p = ui env `GET "/login" () in
        check "default" p "en" "Log in";
        let* p =
          ui env ~extra:(accept "ja-JP,ja;q=0.9,en;q=0.8") `GET "/login" ()
        in
        check "header" p "ja" "ログイン";
        let* p = ui env ~lang:"en" ~extra:(accept "ja") `GET "/login" () in
        check "cookie over header" p "en" "Log in";
        let* p = ui env ~lang:"ja" `GET "/login" () in
        check "cookie" p "ja" "ログイン";
        check_contains "switch" p.text "href=\"/lang/en?next=/login\"";
        let+ p =
          ui env ~lang:"ja" `POST "/login"
            ~form:[ ("email", "owner@example.com"); ("password", "wrong") ]
            ()
        in
        Alcotest.(check int) "wrong" 401 p.status;
        check_contains "error" p.text "メールアドレスかパスワードが違います。");
    test "every page renders in both languages" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let* _ =
          post "/vaults/prod/credentials"
            [ ("key", "GITHUB_TOKEN"); ("value", "ghp_secret") ]
        in
        let* _ =
          post "/vaults/prod/services"
            [
              ("name", "github");
              ("host", "api.github.com");
              ("enabled", "on");
              ("auth_type", "bearer");
              ("bearer_token", "GITHUB_TOKEN");
            ]
        in
        let pages =
          [
            "/vaults";
            "/vaults/prod/services";
            "/vaults/prod/services/new";
            "/vaults/prod/services/github/edit";
            "/vaults/prod/credentials";
            "/vaults/prod/agents";
            "/vaults/prod/log";
            "/vaults/prod/settings";
            "/agents";
            "/agents/claude";
            "/users";
            "/account";
            "/settings";
          ]
        in
        let* () =
          Lwt_list.iter_s
            (fun (code, words) ->
              Lwt_list.iter_s
                (fun target ->
                  let+ p = ui env ~session ~lang:code `GET target () in
                  let what = code ^ " " ^ target in
                  Alcotest.(check int) what 200 p.status;
                  List.iter
                    (check_contains what p.text)
                    (Printf.sprintf "<html lang=\"%s\">" code
                    :: Printf.sprintf "href=\"/lang/%s?next="
                         (if code = "en" then "ja" else "en")
                    :: words))
                pages)
            [ ("en", [ "Log out"; "Settings" ]); ("ja", [ "ログアウト"; "設定" ]) ]
        in
        let* p =
          ui env ~session `GET "/vaults/prod/log?service=github&agent=claude" ()
        in
        (* Follow the switch's link, as a browser would. *)
        let link =
          let prefix = "href=\"/lang/ja?" in
          let rec find i =
            if String.sub p.text i (String.length prefix) = prefix then i + 6
            else find (i + 1)
          in
          let start = find 0 in
          String.sub p.text start (String.index_from p.text start '"' - start)
        in
        let+ p = ui env `GET link () in
        Alcotest.(check (option string))
          "the query is kept"
          (Some "/vaults/prod/log?service=github&agent=claude") p.location);
    test "a page rendered for a POST switches back to the form's page"
      (fun env ->
        let* session, csrf = log_in env in
        let+ p =
          ui env ~session ~csrf ~lang:"ja"
            ~extra:[ ("Referer", "http://127.0.0.1:14321/users") ]
            `POST "/users"
            ~form:[ ("email", "short@example.com"); ("password", "short") ]
            ()
        in
        check_contains "error" p.text "パスワードは 12 文字以上にしてください。";
        check_contains "back" p.text "href=\"/lang/en?next=/users\"");
    test "assets, and 404s under /api are JSON" (fun env ->
        let* p = ui env `GET "/assets/htmx-2.0.11.min.js" () in
        Alcotest.(check int) "htmx" 200 p.status;
        Alcotest.(check bool) "htmx size" true (String.length p.text > 40_000);
        let* p = ui env `GET Ui.css_path () in
        Alcotest.(check int) "css" 200 p.status;
        check_contains "css" p.text "--accent-fill: #5a43db";
        let* p = ui env `GET Ui.js_path () in
        Alcotest.(check int) "js" 200 p.status;
        check_contains "js" p.text "htmx:confirm";
        let* p = ui env `GET Ui.favicon_path () in
        Alcotest.(check int) "favicon" 200 p.status;
        check_contains "favicon" p.text "<svg";
        let* p = ui env `GET "/login" () in
        check_contains "linked" p.text Ui.css_path;
        check_contains "icon linked" p.text Ui.favicon_path;
        check_contains "logo" p.text "class=\"keystile-logo\"";
        let* p = ui env `GET "/api/v1/nothing" () in
        Alcotest.(check int) "api 404" 404 p.status;
        ignore (Yojson.Safe.from_string p.text);
        let+ p = ui env `GET "/nothing" () in
        Alcotest.(check int) "ui 404" 404 p.status);
  ]

(* Requests that arrive at any time, as at a running server. None of them
   may fail with "database is locked" while the store changes connections or
   another request writes. *)
let concurrency_tests =
  [
    test "requests at the same time" (fun env ->
        let one i =
          let* () = Lwt_unix.sleep (float_of_int i *. 0.0002) in
          let name = Printf.sprintf "vault-%d" i in
          let* r =
            call_json env `POST "/api/v1/vaults"
              ~body:(`Assoc [ ("name", `String name) ])
              ()
          in
          let _ = expect "create vault" 201 r in
          let* r =
            call_json env `PATCH ("/api/v1/vaults/" ^ name)
              ~body:
                (`Assoc [ ("unmatched_host_policy", `String "passthrough") ])
              ()
          in
          let _ = expect "update vault" 200 r in
          let* r =
            call_json env `PUT
              ("/api/v1/vaults/" ^ name ^ "/credentials/TOKEN")
              ~body:(`Assoc [ ("value", `String "secret") ])
              ()
          in
          let _ = expect "put credential" 204 r in
          let+ r = call_json env `GET "/api/v1/vaults" () in
          ignore (expect "list vaults" 200 r)
        in
        Lwt.join (List.init 1000 one));
  ]

(* Logging in with an OpenID Connect provider: a fake one on a loopback port,
   reached with keystile's own HTTP client. *)

module Oidc = Keystile_oidc.Oidc
module Oidc_http = Keystile_oidc.Oidc_http

(* A client for the fake provider whose logins wait in [store]: of this
   server, or of another one on the same database. *)
let idp_client env idp store =
  Oidc.create
    ~flows:(Api.oidc_flows store env.api.dek)
    {
      issuer = Fake_idp.issuer idp;
      client_id = "keystile";
      client_secret = None;
      redirect_uri = "http://keystile.test/oidc/callback";
    }
    (Oidc_http.http
       ~authenticator:
         (X509.Authenticator.chain_of_trust ~time:(fun () -> None) [])
       ())

let with_idp ?(password_login = true) ?create_users env f =
  let* idp = Fake_idp.start () in
  let client = idp_client env idp env.store in
  let api =
    {
      env.api with
      oidc = Some { Api.client; name = "Test IdP"; create_users };
      password_login;
    }
  in
  f idp api

(* A request to the UI with the provider. *)
let go env api ?extra ?form meth target () =
  ui ~api_of:(fun _ -> api) ?extra env meth target ?form ()

let link env idp subject =
  let* u =
    Store.find_user_by_email env.store "owner@example.com"
    |> Lwt.map (fun r -> Option.get (Result.get_ok r))
  in
  Lwt.map Result.get_ok
    (Store.link_identity env.store ~user_id:u.id ~issuer:(Fake_idp.issuer idp)
       ~subject ~email:None)

let set_cookie name (p : page) =
  List.find_map
    (fun v ->
      let prefix = name ^ "=" in
      if String.starts_with ~prefix v then Some v else None)
    p.set_cookies

let cookie_value v = List.hd (String.split_on_char ';' v)

(* GET /oidc/login, then the provider, then the callback with the flow's
   cookie. *)
let oidc_login ?email ?claims env api idp ~subject =
  let* p = go env api `GET "/oidc/login" () in
  Alcotest.(check int) "to the provider" 303 p.status;
  let location = Uri.of_string (Option.get p.location) in
  Alcotest.(check string) "authorize" "/authorize" (Uri.path location);
  let flow = Option.get (set_cookie "keystile_oidc" p) in
  let query = Fake_idp.authorize ?email ?claims idp ~subject location in
  let target =
    Uri.to_string
      (Uri.make ~path:"/oidc/callback"
         ~query:(List.map (fun (k, v) -> (k, [ v ])) query)
         ())
  in
  go env api ~extra:[ ("Cookie", cookie_value flow) ] `GET target ()

let oidc_tests =
  [
    test "the login page shows the provider, and no form without passwords"
      (fun env ->
        let* () =
          with_idp env (fun _ api ->
              let+ p = go env api `GET "/login" () in
              check_contains "button" p.text "Log in with Test IdP";
              check_contains "link" p.text {|href="/oidc/login"|};
              check_contains "not boosted" p.text {|hx-boost="false"|};
              check_contains "password" p.text {|name="password"|})
        in
        with_idp ~password_login:false env (fun _ api ->
            let+ p = go env api `GET "/login" () in
            check_contains "button" p.text "Log in with Test IdP";
            Alcotest.(check bool)
              "no password" false
              (contains p.text {|name="password"|})));
    test "passwords are refused when they are turned off" (fun env ->
        with_idp ~password_login:false env (fun _ api ->
            let* p =
              go env api `POST "/login"
                ~form:
                  [
                    ("email", "owner@example.com"); ("password", owner_password);
                  ]
                ()
            in
            Alcotest.(check int) "form" 403 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            let api = { env.api with password_login = false } in
            let env' = { env with api } in
            let* r =
              call_json env'
                ~auth:(Basic ("owner@example.com", owner_password))
                `POST "/api/v1/tokens"
                ~body:(`Assoc [ ("name", `String "cli") ])
                ()
            in
            let _ = expect "basic" 403 r in
            let+ r =
              call_json env' `POST "/api/v1/tokens"
                ~body:(`Assoc [ ("name", `String "cli") ])
                ()
            in
            ignore (expect "an API token still works" 201 r)));
    test "logging in with the provider reaches the vaults" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "alice" in
            let* p = go env api `GET "/oidc/login" () in
            let flow = Option.get (set_cookie "keystile_oidc" p) in
            check_contains "lax" flow "SameSite=Lax";
            check_contains "http only" flow "HttpOnly";
            let* p = oidc_login env api idp ~subject:"alice" in
            Alcotest.(check int) "callback" 200 p.status;
            check_contains "moves on" p.text {|content="0;url=/vaults"|};
            check_contains "dropped"
              (Option.get (set_cookie "keystile_oidc" p))
              "keystile_oidc=;";
            let session = Option.get p.cookie in
            let+ p = ui env ~session `GET "/vaults" () in
            Alcotest.(check int) "vaults" 200 p.status;
            check_contains "vaults" p.text "Add vault"));
    test "a login started on one server finishes on another" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "alice" in
            let* p = go env api `GET "/oidc/login" () in
            let flow =
              cookie_value (Option.get (set_cookie "keystile_oidc" p))
            in
            let query =
              Fake_idp.authorize idp ~subject:"alice"
                (Uri.of_string (Option.get p.location))
            in
            let target =
              Uri.to_string
                (Uri.make ~path:"/oidc/callback"
                   ~query:(List.map (fun (k, v) -> (k, [ v ])) query)
                   ())
            in
            let* () =
              Test_db.with_second_store env.store (fun other ->
                  let other_api =
                    {
                      api with
                      store = other;
                      oidc =
                        Some
                          {
                            Api.client = idp_client env idp other;
                            name = "Test IdP";
                            create_users = None;
                          };
                    }
                  in
                  let+ p =
                    go env other_api ~extra:[ ("Cookie", flow) ] `GET target ()
                  in
                  Alcotest.(check int) "callback" 200 p.status;
                  check_contains "moves on" p.text {|content="0;url=/vaults"|})
            in
            let+ p = go env api ~extra:[ ("Cookie", flow) ] `GET target () in
            Alcotest.(check int) "used once" 403 p.status));
    test "a waiting login is sealed in the database" (fun env ->
        with_idp env (fun _ api ->
            let* p = go env api `GET "/oidc/login" () in
            let key =
              let v =
                cookie_value (Option.get (set_cookie "keystile_oidc" p))
              in
              String.sub v 14 (String.length v - 14)
            in
            let state =
              Option.get
                (Uri.get_query_param
                   (Uri.of_string (Option.get p.location))
                   "state")
            in
            let* r = Store.take_oidc_flow env.store ~key_hash:key in
            Alcotest.(check bool) "not under the key itself" true (r = Ok None);
            let+ r =
              Store.take_oidc_flow env.store
                ~key_hash:(Keystile_crypto.Crypto.hash_token key)
            in
            match r with
            | Ok (Some c) ->
                Alcotest.(check bool) "state hidden" false (contains c state)
            | _ -> Alcotest.fail "no flow under the key's hash"));
    test "an identity linked to no user is refused" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "alice" in
            let+ p = oidc_login env api idp ~subject:"mallory" in
            Alcotest.(check int) "refused" 403 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            check_contains "message" p.text "not linked to a keystile user"));
    test "the callback needs this browser's flow" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "alice" in
            let* p = go env api `GET "/oidc/login" () in
            let query =
              Fake_idp.authorize idp ~subject:"alice"
                (Uri.of_string (Option.get p.location))
            in
            let target =
              "/oidc/callback?"
              ^ String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) query)
            in
            let* p = go env api `GET target () in
            Alcotest.(check int) "no cookie" 403 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            (* Another browser's flow, with the attacker's code. *)
            let* p = go env api `GET "/oidc/login" () in
            let other = Option.get (set_cookie "keystile_oidc" p) in
            let+ p =
              go env api
                ~extra:[ ("Cookie", cookie_value other) ]
                `GET target ()
            in
            Alcotest.(check int) "another flow" 403 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            check_contains "message" p.text "could not be checked"));
    test "the provider's refusal is shown" (fun env ->
        with_idp env (fun _ api ->
            let* p = go env api `GET "/oidc/login" () in
            let flow = Option.get (set_cookie "keystile_oidc" p) in
            let state =
              Option.get
                (Uri.get_query_param
                   (Uri.of_string (Option.get p.location))
                   "state")
            in
            let+ p =
              go env api
                ~extra:[ ("Cookie", cookie_value flow) ]
                `GET
                ("/oidc/callback?error=access_denied&state=" ^ state)
                ()
            in
            Alcotest.(check int) "refused" 403 p.status;
            check_contains "message" p.text "Test IdP did not log you in"));
    test "without a provider there is no OIDC login" (fun env ->
        let* p = ui env `GET "/oidc/login" () in
        Alcotest.(check int) "login" 404 p.status;
        let+ p = ui env `GET "/login" () in
        Alcotest.(check bool) "no button" false (contains p.text "/oidc/login"));
  ]

(* Linking identities to users. *)

let owner env =
  Lwt.map
    (fun r -> Option.get (Result.get_ok r))
    (Store.find_user_by_email env.store "owner@example.com")

let add_user env email =
  Lwt.map Result.get_ok
    (Store.create_user env.store ~email
       ~password_hash:(Crypto.hash_password ~params:fast "password of bob")
       ~instance_role:Owner)

(* The callback for a provider's answer, with the flow's cookie. *)
let callback env api idp ~subject (p : page) =
  let location = Uri.of_string (Option.get p.location) in
  let flow = Option.get (set_cookie "keystile_oidc" p) in
  let query = Fake_idp.authorize idp ~subject location in
  go env api
    ~extra:[ ("Cookie", cookie_value flow) ]
    `GET
    (Uri.to_string
       (Uri.make ~path:"/oidc/callback"
          ~query:(List.map (fun (k, v) -> (k, [ v ])) query)
          ()))
    ()

(* The code of a link URL shown once on the page. *)
let link_code text =
  let i = find_from text 0 "/oidc/link#" + String.length "/oidc/link#" in
  let j = find_from text i "<" in
  String.sub text i (j - i)

let link_tests =
  [
    test "an owner links an account from the account page" (fun env ->
        with_idp env (fun idp api ->
            let* session, csrf = log_in env in
            let* p =
              ui ~api_of:(fun _ -> api) env ~session `GET "/account" ()
            in
            check_contains "button" p.text "Link a Test IdP account";
            check_contains "not boosted" p.text {|hx-boost="false"|};
            let* p =
              ui
                ~api_of:(fun _ -> api)
                env ~session `POST "/account/identities" ~form:[] ()
            in
            Alcotest.(check int) "needs the CSRF token" 403 p.status;
            let* p =
              ui
                ~api_of:(fun _ -> api)
                env ~session ~csrf `POST "/account/identities" ~form:[] ()
            in
            Alcotest.(check int) "to the provider" 303 p.status;
            let* p = callback env api idp ~subject:"alice" p in
            Alcotest.(check int) "linked" 200 p.status;
            check_contains "back" p.text {|content="0;url=/account"|};
            let* p =
              ui ~api_of:(fun _ -> api) env ~session `GET "/account" ()
            in
            check_contains "listed" p.text "alice@example.com";
            let* p = oidc_login env api idp ~subject:"alice" in
            Alcotest.(check int) "logs in" 200 p.status;
            Alcotest.(check bool) "session" true (p.cookie <> None);
            (* Unlinking one's own keeps this session. *)
            let* u = owner env in
            let* ids =
              Lwt.map Result.get_ok
                (Store.list_identities ~user_id:u.id env.store)
            in
            let* p =
              ui
                ~api_of:(fun _ -> api)
                env ~session ~csrf `POST
                (Printf.sprintf "/account/identities/%s/delete" (List.hd ids).id)
                ~form:[] ()
            in
            Alcotest.(check int) "unlinked" 303 p.status;
            let* p =
              ui ~api_of:(fun _ -> api) env ~session `GET "/account" ()
            in
            Alcotest.(check int) "still logged in" 200 p.status;
            let+ p = oidc_login env api idp ~subject:"alice" in
            Alcotest.(check int) "no longer logs in" 403 p.status));
    test "a link URL links whoever opens it, once" (fun env ->
        with_idp env (fun idp api ->
            let* bob = add_user env "bob@example.com" in
            let* session, csrf = log_in env in
            let* p =
              ui
                ~api_of:(fun _ -> api)
                env ~session ~csrf `POST
                (Printf.sprintf "/users/%s/link-url" bob.id)
                ~form:[] ()
            in
            Alcotest.(check int) "created" 200 p.status;
            check_contains "url" p.text "http://keystile.test/oidc/link#";
            let code = link_code p.text in
            let* p = go env api `GET "/oidc/link" () in
            Alcotest.(check int) "page" 200 p.status;
            check_contains "form" p.text {|id="link-code"|};
            let* p =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            Alcotest.(check int) "to the provider" 303 p.status;
            let* p = callback env api idp ~subject:"bob-at-idp" p in
            Alcotest.(check int) "linked" 200 p.status;
            check_contains "moves on" p.text {|content="0;url=/vaults"|};
            let bob_session = Option.get p.cookie in
            (* The record names bob by his email, as the filter does. *)
            let* r =
              Store.list_audit env.store
                {
                  Store.audit_filter with
                  audit_actor = Some "bob@example.com";
                  audit_action = Some "identity.link";
                }
            in
            Alcotest.(check (list string))
              "recorded as bob" [ "bob@example.com" ]
              (List.map
                 (fun (e : Store.audit_event) -> e.actor.actor_label)
                 (Result.get_ok r));
            let* p = ui env ~session:bob_session `GET "/account" () in
            check_contains "as bob" p.text "bob@example.com";
            let* p =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            Alcotest.(check int) "used" 410 p.status;
            check_contains "message" p.text "This link URL no longer works.";
            let* p =
              go env api `POST "/oidc/link" ~form:[ ("code", "guess") ] ()
            in
            Alcotest.(check int) "unknown" 410 p.status;
            let+ p = oidc_login env api idp ~subject:"bob-at-idp" in
            Alcotest.(check int) "bob logs in" 200 p.status));
    test "a link URL ends when its maker is no longer an owner" (fun env ->
        with_idp env (fun idp api ->
            let* bob = add_user env "bob@example.com" in
            let sql query (u : Store.user) (module C : Caqti_lwt.CONNECTION) =
              C.exec
                Caqti_request.Infix.(
                  (Caqti_type.string ->. Caqti_type.unit) query)
                u.id
            in
            let demoted =
              "UPDATE users SET instance_role = 'member' WHERE id = ?"
            and deleted = "DELETE FROM users WHERE id = ?" in
            let now f request =
              let* () = f in
              request ()
            in
            let get r = Lwt.map (fun r -> ignore (Result.get_ok r)) r in
            (* [change] is saved before what [request] saves. *)
            let changes =
              [
                ( "demoted",
                  fun (u : Store.user) request ->
                    now
                      (get (Store.set_instance_role env.store u.id Member))
                      request );
                ( "deleted",
                  fun u request ->
                    now (get (Store.delete_user env.store u.id)) request );
                (* The role is gone, and the URL is still there. *)
                ( "demoted, with the URL left",
                  fun u request ->
                    now
                      (get (Store.in_transaction env.store (sql demoted u)))
                      request );
                ( "deleted, with the URL left",
                  fun u request ->
                    now
                      (get (Store.in_transaction env.store (sql deleted u)))
                      request );
                ( "demoted by another server",
                  fun u request ->
                    Test_db.while_locked env.store (sql demoted u) request );
                ( "deleted by another server",
                  fun u request ->
                    Test_db.while_locked env.store (sql deleted u) request );
              ]
            in
            let new_code maker =
              let+ url = Api.new_link_url api ~created_by:maker bob in
              List.nth (String.split_on_char '#' (fst (Result.get_ok url))) 1
            in
            let open_url code =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            let identities () =
              let+ l = Store.list_identities ~user_id:bob.id env.store in
              List.length (Result.get_ok l)
            in
            let refused what (p : page) =
              Alcotest.(check int) what 410 p.status;
              Alcotest.(check (option string))
                (what ^ ": no session") None p.cookie;
              check_contains what p.text "This link URL no longer works."
            in
            let* first = owner_id env in
            let* others = new_code first in
            let* () =
              Lwt_list.iteri_s
                (fun i (what, change) ->
                  let* maker =
                    add_user env (Printf.sprintf "maker%d@example.com" i)
                  in
                  let* opened = new_code maker.id in
                  let* unopened = new_code maker.id in
                  let* p = open_url opened in
                  Alcotest.(check int) "to the provider" 303 p.status;
                  let* p =
                    change maker (fun () ->
                        callback env api idp ~subject:"bob-at-idp" p)
                  in
                  refused (what ^ ", at the provider") p;
                  let* p = open_url unopened in
                  refused (what ^ ", not opened yet") p;
                  let+ n = identities () in
                  Alcotest.(check int) (what ^ ": not linked") 0 n)
                changes
            in
            (* Another owner's URL for the same user is as good as before. *)
            let* p = open_url others in
            let* p = callback env api idp ~subject:"bob-at-idp" p in
            Alcotest.(check int) "another owner's" 200 p.status;
            let+ n = identities () in
            Alcotest.(check int) "linked" 1 n));
    test "an expired link URL is refused" (fun env ->
        with_idp env (fun _ api ->
            let* bob = add_user env "bob@example.com" in
            let* maker = owner_id env in
            let* _ =
              Store.create_link_url env.store ~user_id:bob.id
                ~token_hash:(Crypto.hash_token "old-code")
                ~created_by:maker
                ~expires_at:
                  (Option.get
                     (Ptime.sub_span (Ptime_clock.now ())
                        (Ptime.Span.of_int_s 1)))
            in
            let+ p =
              go env api `POST "/oidc/link" ~form:[ ("code", "old-code") ] ()
            in
            Alcotest.(check int) "expired" 410 p.status));
    test "an identity linked to one user is not linked to another" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "alice" in
            let* bob = add_user env "bob@example.com" in
            let* maker = owner_id env in
            let* url = Api.new_link_url api ~created_by:maker bob in
            let code =
              let u, _ = Result.get_ok url in
              List.nth (String.split_on_char '#' u) 1
            in
            let* p =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            let* p = callback env api idp ~subject:"alice" p in
            Alcotest.(check int) "conflict" 409 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            check_contains "message" p.text "already linked";
            let+ p =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            Alcotest.(check int) "the URL still works" 303 p.status));
    test "an owner unlinks another user, which ends their sessions" (fun env ->
        with_idp env (fun idp api ->
            let* bob = add_user env "bob@example.com" in
            let* i =
              Lwt.map Result.get_ok
                (Store.link_identity env.store ~user_id:bob.id
                   ~issuer:(Fake_idp.issuer idp) ~subject:"bob-at-idp"
                   ~email:(Some "bob@idp.example"))
            in
            let* p = oidc_login env api idp ~subject:"bob-at-idp" in
            let bob_session = Option.get p.cookie in
            let* session, csrf = log_in env in
            let* p = ui ~api_of:(fun _ -> api) env ~session `GET "/users" () in
            check_contains "listed" p.text "bob@idp.example";
            let page = "/users/" ^ bob.id in
            check_contains "the user's page" p.text
              (Printf.sprintf {|href="%s"|} page);
            let* p = ui ~api_of:(fun _ -> api) env ~session `GET page () in
            check_contains "listed there" p.text "bob@idp.example";
            check_contains "link URL" p.text "Create link URL";
            let* p =
              ui
                ~api_of:(fun _ -> api)
                env ~session ~csrf `POST
                (Printf.sprintf "/users/%s/identities/%s/delete" bob.id i.id)
                ~form:[] ()
            in
            Alcotest.(check int) "unlinked" 303 p.status;
            Alcotest.(check (option string)) "back" (Some page) p.location;
            let* p = ui env ~session:bob_session `GET "/vaults" () in
            Alcotest.(check (option string))
              "bob is out" (Some "/login") p.location;
            let+ p = oidc_login env api idp ~subject:"bob-at-idp" in
            Alcotest.(check int) "and cannot log in" 403 p.status));
    test "an owner unlinking themselves from their user page stays logged in"
      (fun env ->
        with_idp env (fun idp api ->
            let* u = owner env in
            let* i = link env idp "alice" in
            let* session, csrf = log_in env in
            let* p =
              ui ~api_of:(fun _ -> api) env ~session `GET ("/users/" ^ u.id) ()
            in
            check_contains "own confirmation" p.text "Your other sessions";
            let* p =
              ui
                ~api_of:(fun _ -> api)
                env ~session ~csrf `POST
                (Printf.sprintf "/users/%s/identities/%s/delete" u.id i.id)
                ~form:[] ()
            in
            Alcotest.(check int) "unlinked" 303 p.status;
            let+ p = ui env ~session `GET "/vaults" () in
            Alcotest.(check int) "still logged in" 200 p.status));
    test
      "the question names the account to unlink, and the dialog's button does \
       not" (fun env ->
        let* bob = add_user env "bob@example.com" in
        let* ids =
          Lwt_list.map_s
            (fun email ->
              Lwt.map Result.get_ok
                (Store.link_identity env.store ~user_id:bob.id
                   ~issuer:"https://idp.test" ~subject:("sub of " ^ email)
                   ~email:(Some email)))
            [ "bob@idp.example"; "bob.at.work@idp.example" ]
        in
        let* session, _ = log_in env in
        Lwt_list.iter_s
          (fun (lang, unlink, question) ->
            let+ p = ui env ~session ~lang `GET ("/users/" ^ bob.id) () in
            List.iter
              (fun (i : Store.identity) ->
                let email = Option.get i.email in
                let form =
                  let start =
                    find_from p.text 0
                      (Printf.sprintf
                         {|action="/users/%s/identities/%s/delete"|} bob.id i.id)
                  in
                  String.sub p.text start
                    (find_from p.text start "</form>" - start)
                in
                let check what =
                  check_contains
                    (Printf.sprintf "%s, %s, %s" lang email what)
                    form
                in
                check "the menu's item" (Printf.sprintf ">%s</button>" unlink);
                check "the dialog's question"
                  (Printf.sprintf {|data-hx-confirm="%s|} (question email));
                check "the dialog's button"
                  (Printf.sprintf {|data-confirm-label="%s"|} unlink))
              ids)
          [
            ("en", "Unlink", Printf.sprintf "Unlink %s?");
            ("ja", "結びつけを外す", Printf.sprintf "%s の結びつけを外しますか？");
          ]);
    test "identities and link URLs in the API" (fun env ->
        with_idp env (fun idp api ->
            let env' = { env with api } in
            let* u = owner env in
            let* i = link env idp "alice" in
            let* r = call_json env' `GET ("/api/v1/users/" ^ u.id) () in
            let j = expect "user" 200 r in
            let ids = Yojson.Safe.Util.(member "identities" j |> to_list) in
            Alcotest.(check (list string))
              "identities" [ "alice" ]
              (List.map (fun j -> to_string (member "subject" j)) ids);
            let* r = call_json env' `GET "/api/v1/me/identities" () in
            Alcotest.(check int)
              "mine" 1
              (List.length (items (expect "mine" 200 r)));
            let* r =
              call_json env' `POST ("/api/v1/users/" ^ u.id ^ "/link-urls") ()
            in
            let j = expect "link URL" 201 r in
            Alcotest.(check bool)
              "url" true
              (String.starts_with ~prefix:"http://keystile.test/oidc/link#"
                 (to_string (member "url" j)));
            let* r =
              call_json env `POST ("/api/v1/users/" ^ u.id ^ "/link-urls") ()
            in
            let _ = expect "no provider" 409 r in
            let* r =
              call_json env' `DELETE ("/api/v1/me/identities/" ^ i.id) ()
            in
            let _ = expect "unlink mine" 204 r in
            let* r =
              call_json env' `DELETE ("/api/v1/me/identities/" ^ i.id) ()
            in
            let _ = expect "gone" 404 r in
            let* i = link env idp "alice" in
            let+ r =
              call_json env' `DELETE
                (Printf.sprintf "/api/v1/users/%s/identities/%s" u.id i.id)
                ()
            in
            ignore (expect "unlink a user's" 204 r)));
  ]

(* Behind a trusted reverse proxy, the client's address comes from
   X-Forwarded-For. *)
let trusted_proxy_tests =
  let module T = Keystile_web.Trusted_proxy in
  let trusted =
    List.map
      (fun s -> Result.get_ok (T.prefix_of_string s))
      [ "127.0.0.1"; "10.0.0.0/8"; "2001:db8:ffff::/48" ]
  in
  (* Logs in with a password through the middleware, from [peer]. *)
  let attempt env ~peer ?(xff = []) ~password () =
    let headers =
      ( "Authorization",
        "Basic " ^ Base64.encode_string ("owner@example.com:" ^ password) )
      :: List.map (fun v -> ("X-Forwarded-For", v)) xff
    in
    let req =
      Dream.request ~method_:`POST ~target:"/api/v1/tokens" ~headers
        {|{"name": "cli"}|}
    in
    Dream.set_client req peer;
    let+ resp = T.middleware trusted (Api.handler env.api) req in
    Dream.status_to_int (Dream.status resp)
  in
  let fail_five env ~peer ?xff () =
    Lwt_list.iter_s
      (fun i ->
        let+ status =
          attempt env ~peer
            ?xff:(Option.map (fun f -> f i) xff)
            ~password:"wrong password!" ()
        in
        Alcotest.(check int) "wrong" 401 status)
      (List.init 5 Fun.id)
  in
  [
    Alcotest_lwt.test_case_sync "the client from X-Forwarded-For" `Quick
      (fun () ->
        List.iter
          (fun (what, peer, headers, expected) ->
            Alcotest.(check string)
              what expected
              (T.client ~trusted ~peer headers))
          [
            ( "untrusted peer",
              "192.0.2.1:1234",
              [ "203.0.113.5" ],
              "192.0.2.1:1234" );
            ("trusted peer", "127.0.0.1:5000", [ "203.0.113.5" ], "203.0.113.5");
            ("no header", "127.0.0.1:5000", [], "127.0.0.1:5000");
            ( "hops from the right, past trusted ones",
              "127.0.0.1:5000",
              [ "198.51.100.7, 203.0.113.5, 10.0.0.2" ],
              "203.0.113.5" );
            ( "several headers in order",
              "127.0.0.1:5000",
              [ "198.51.100.7"; "203.0.113.5 ,10.0.0.2" ],
              "203.0.113.5" );
            ( "all trusted: the leftmost",
              "127.0.0.1:5000",
              [ "10.0.0.3, 10.0.0.2" ],
              "10.0.0.3" );
            ( "IPv6 peer and client",
              "2001:db8:ffff::1:443",
              [ "2001:db8::5" ],
              "[2001:db8::5]" );
            ( "IPv4 on a dual-stack socket",
              "::ffff:127.0.0.1:5000",
              [ "::ffff:203.0.113.5" ],
              "203.0.113.5" );
            ( "not an address",
              "127.0.0.1:5000",
              [ "203.0.113.5, nonsense" ],
              "127.0.0.1:5000" );
            ( "with a port",
              "127.0.0.1:5000",
              [ "203.0.113.5:8080" ],
              "127.0.0.1:5000" );
            ( "empty entry",
              "127.0.0.1:5000",
              [ "203.0.113.5,,10.0.0.2" ],
              "127.0.0.1:5000" );
            ("empty header", "127.0.0.1:5000", [ "" ], "127.0.0.1:5000");
            ( "not an address, left of the client",
              "127.0.0.1:5000",
              [ "nonsense, 203.0.113.5" ],
              "203.0.113.5" );
            ( "with a port, left of the client",
              "127.0.0.1:5000",
              [ "203.0.113.9:1, 203.0.113.5" ],
              "203.0.113.5" );
          ];
        List.iter
          (fun (what, headers, expected) ->
            Alcotest.(check string)
              what expected
              (T.socket_client ~trusted headers))
          [
            ("socket, no header", [], "unix");
            ("socket", [ "203.0.113.5" ], "203.0.113.5");
            ( "socket, past a trusted hop",
              [ "203.0.113.5, 10.0.0.2" ],
              "203.0.113.5" );
            ("socket, not an address", [ "nonsense" ], "unix");
          ];
        Alcotest.(check string)
          "no trusted ranges" "127.0.0.1:5000"
          (T.client ~trusted:[] ~peer:"127.0.0.1:5000" [ "203.0.113.5" ]);
        List.iter
          (fun (s, ok) ->
            Alcotest.(check bool) s ok (Result.is_ok (T.prefix_of_string s)))
          [
            ("127.0.0.1", true);
            ("10.0.0.0/8", true);
            ("::1/128", true);
            ("nonsense", false);
            ("10.0.0.0/33", false);
            ("0.0.0.0/0", false);
            ("::/0", false);
          ]);
    test "two clients behind a trusted proxy have their own limits" (fun env ->
        let* () =
          fail_five env ~peer:"127.0.0.1:40000"
            ~xff:(fun _ -> [ "203.0.113.1" ])
            ()
        in
        let* status =
          attempt env ~peer:"127.0.0.1:40001" ~xff:[ "203.0.113.1" ]
            ~password:owner_password ()
        in
        Alcotest.(check int) "the one who failed" 429 status;
        let+ status =
          attempt env ~peer:"127.0.0.1:40002" ~xff:[ "203.0.113.2" ]
            ~password:owner_password ()
        in
        Alcotest.(check int) "another client" 201 status);
    test "X-Forwarded-For from an untrusted peer is ignored" (fun env ->
        let* () =
          fail_five env ~peer:"192.0.2.50:40000"
            ~xff:(fun i -> [ Printf.sprintf "203.0.113.%d" (i + 1) ])
            ()
        in
        let+ status =
          attempt env ~peer:"192.0.2.50:40001" ~xff:[ "203.0.113.99" ]
            ~password:owner_password ()
        in
        Alcotest.(check int) "counted by the peer" 429 status);
    test "a forged entry left of the proxy's does not escape the limit"
      (fun env ->
        let* () =
          fail_five env ~peer:"127.0.0.1:40000"
            ~xff:(fun i -> [ Printf.sprintf "198.51.100.%d, 203.0.113.1" i ])
            ()
        in
        let+ status =
          attempt env ~peer:"127.0.0.1:40001"
            ~xff:[ "198.51.100.99, 203.0.113.1" ]
            ~password:owner_password ()
        in
        Alcotest.(check int) "counted by the last hop" 429 status);
  ]

(* Roles on the instance *)

module Role = Keystile_core.Role

(* A user with the role, and an API token of theirs. *)
let add_user env ~email role =
  let password = "password of " ^ email in
  let* u =
    Store.create_user env.store ~email
      ~password_hash:(Crypto.hash_password ~params:fast password)
      ~instance_role:role
  in
  let u = Result.get_ok u in
  let token = Crypto.new_token Crypto.Api in
  let+ _ =
    Store.create_api_token env.store ~user_id:u.id ~name:"test"
      ~token_hash:(Crypto.hash_token token) ~expires_at:None
  in
  (u, token, password)

let ui_session env ~email ~password =
  let+ p =
    ui env `POST "/login" ~form:[ ("email", email); ("password", password) ] ()
  in
  Alcotest.(check int) ("login " ^ email) 303 p.status;
  let s = Option.get p.cookie in
  (s, Ui.csrf_of_token s)

(* The three kinds of tokens that may have an expiry. Each takes the body and
   the form of a token named "t", without the expiry, and counts its tokens. *)
let token_kinds =
  let count list env =
    Lwt.map (fun r -> List.length (Result.get_ok r)) (list env)
  in
  [
    ( "an API token",
      "/api/v1/tokens",
      [ ("name", "t") ],
      "/account/tokens",
      count (fun env ->
          let* user_id = owner_id env in
          Store.list_api_tokens env.store ~user_id) );
    ( "a run token",
      "/api/v1/run-tokens",
      [ ("name", "t"); ("agent", "bot"); ("vault", "main") ],
      "/agents/bot/run-tokens",
      count (fun env -> Store.list_run_tokens env.store ()) );
    ( "an agent token",
      "/api/v1/agents/bot/tokens",
      [ ("name", "t") ],
      "/agents/bot/agent-tokens",
      count (fun env -> Store.list_agent_tokens env.store ()) );
  ]

let each_token_kind f env =
  (* A clock that stands still, for exact expiries. *)
  let start = Ptime.truncate ~frac_s:0 (Ptime_clock.now ()) in
  let env = { env with api = { env.api with now = (fun () -> start) } } in
  let post path fields =
    let body = `Assoc (List.map (fun (k, v) -> (k, `String v)) fields) in
    let+ r = call_json env `POST path ~body () in
    ignore (expect path 201 r)
  in
  let* () = post "/api/v1/vaults" [ ("name", "main") ] in
  let* () = post "/api/v1/agents" [ ("name", "bot") ] in
  let* r = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
  ignore (expect "access" 204 r);
  Lwt_list.iter_s (f env start) token_kinds

let last_second =
  Option.get (Ptime.of_date_time ((9999, 12, 31), ((23, 59, 59), 0)))

let seconds_until_last start =
  Option.get (Ptime.Span.to_int_s (Ptime.diff last_second start))

let token_expiry_tests =
  [
    test "an expiry that is not in the future, or too far, makes no token"
      (each_token_kind (fun env start (kind, path, fields, _, count) ->
           let fields = List.map (fun (k, v) -> (k, `String v)) fields in
           let* before = count env in
           let* () =
             Lwt_list.iter_s
               (fun (what, v) ->
                 let body = `Assoc (("expires_in_seconds", v) :: fields) in
                 let+ r = call_json env `POST path ~body () in
                 let j = expect (kind ^ ": " ^ what) 422 r in
                 check_contains what (Yojson.Safe.to_string j)
                   "expires_in_seconds")
               [
                 ("zero", `Int 0);
                 ("negative", `Int (-1));
                 ("min_int", `Int min_int);
                 ("after the year 9999", `Int (seconds_until_last start + 1));
                 ("max_int", `Int max_int);
                 ("over 63 bits", `Intlit "99999999999999999999");
                 ("a fraction", `Float 1.5);
                 ("a string", `String "3600");
               ]
           in
           let+ after = count env in
           Alcotest.(check int) (kind ^ ": none made") before after));
    test "an expiry left out or null is none, and a good one is kept"
      (each_token_kind (fun env start (kind, path, fields, _, _) ->
           let fields = List.map (fun (k, v) -> (k, `String v)) fields in
           let expires extra =
             let+ r =
               call_json env `POST path ~body:(`Assoc (extra @ fields)) ()
             in
             member "expires_at" (expect kind 201 r)
           in
           let after s =
             Option.get (Ptime.add_span start (Ptime.Span.of_int_s s))
           in
           let check what extra expected =
             let+ got = expires extra in
             Alcotest.(check (option string))
               (kind ^ ": " ^ what)
               (Option.map (Ptime.to_rfc3339 ~tz_offset_s:0 ~frac_s:3) expected)
               (Yojson.Safe.Util.to_string_option got)
           in
           let seconds n = [ ("expires_in_seconds", `Int n) ] in
           let* () = check "left out" [] None in
           let* () = check "null" [ ("expires_in_seconds", `Null) ] None in
           let* () = check "a second" (seconds 1) (Some (after 1)) in
           let* () = check "an hour" (seconds 3600) (Some (after 3600)) in
           check "the last second"
             (seconds (seconds_until_last start))
             (Some last_second)));
    test "the forms refuse the same expiries, in both languages"
      (each_token_kind (fun env start (kind, _, fields, target, count) ->
           let* session, csrf = log_in env in
           let post ?lang days =
             ui env ~session ~csrf ?lang `POST target
               ~form:(("days", days) :: fields) ()
           in
           let* before = count env in
           let* () =
             Lwt_list.iter_s
               (fun days ->
                 let what = kind ^ ": " ^ days in
                 let* p = post days in
                 check_contains what p.text
                   ">The expiry must be a whole number of days, 1 or more";
                 let+ p = post ~lang:"ja" days in
                 check_contains what p.text ">期限は 1 以上の整数の日数")
               [
                 "0";
                 "-1";
                 "1.5";
                 "soon";
                 "30 days";
                 (* The day after 9999-12-31. *)
                 string_of_int ((seconds_until_last start / 86400) + 1);
                 (* In seconds, this wraps around to a small positive
                    number: 2^56 * 86400 is a multiple of 2^63. *)
                 string_of_int ((1 lsl 56) + 1);
                 string_of_int (1 - (1 lsl 56));
                 string_of_int max_int;
                 "99999999999999999999";
               ]
           in
           let* after = count env in
           Alcotest.(check int) (kind ^ ": none made") before after;
           let* () =
             Lwt_list.iter_s
               (fun days ->
                 let+ p = post days in
                 check_contains (kind ^ ": " ^ days) p.text "hx-history")
               [ ""; " "; "1"; "90" ]
           in
           let+ after = count env in
           Alcotest.(check int) (kind ^ ": made") (before + 4) after));
    test "a session's hours that are no number make no session" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* _ = post "/vaults/prod/agents" [ ("agent", "claude") ] in
        let* () =
          Lwt_list.iter_s
            (fun hours ->
              let+ p =
                post "/agents/claude/sessions"
                  [ ("vault", "prod"); ("hours", hours) ]
              in
              check_contains hours p.text
                "A session lasts between 5 minutes and 7 days.")
            [ "soon"; "0"; "-1"; "169"; "nan"; "inf"; "1e300" ]
        in
        let sessions () =
          Lwt.map
            (fun r -> List.length (Result.get_ok r))
            (Store.list_sessions env.store ~now:(Ptime_clock.now ()) ())
        in
        let* n = sessions () in
        Alcotest.(check int) "none made" 0 n;
        let* _ =
          post "/agents/claude/sessions" [ ("vault", "prod"); ("hours", "") ]
        in
        let+ n = sessions () in
        Alcotest.(check int) "24 hours if empty" 1 n);
  ]

let agent_token_tests =
  [
    test "only owners make, list and revoke agent tokens" (fun env ->
        let* _ =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let* r =
          call_json env `POST "/api/v1/agents/bot/tokens"
            ~body:
              (`Assoc
                 [ ("name", `String "prod"); ("expires_in_seconds", `Null) ])
            ()
        in
        let j = expect "created" 201 r in
        let token = to_string (member "token" j)
        and id = to_string (member "id" j) in
        Alcotest.(check bool)
          "prefix" true
          (String.starts_with ~prefix:"ks_agent_" token);
        Alcotest.(check bool) "no expiry" true (member "expires_at" j = `Null);
        let* r =
          call_json env `POST "/api/v1/agents/bot/tokens"
            ~body:(`Assoc [ ("name", `String "") ])
            ()
        in
        let _ = expect "no name" 422 r in
        let* r =
          call_json env `POST "/api/v1/agents/nope/tokens"
            ~body:(`Assoc [ ("name", `String "x") ])
            ()
        in
        let _ = expect "no such agent" 404 r in
        (* Stored as its hash only. *)
        let* rows =
          Store.in_transaction env.store
            (fun (module C : Caqti_lwt.CONNECTION) ->
              C.collect_list
                (Caqti_request.Infix.(Caqti_type.(unit ->* string))
                   ~oneshot:true "SELECT token_hash FROM agent_tokens")
                ())
        in
        Alcotest.(check (list string))
          "hash"
          [ Crypto.hash_token token ]
          (Result.get_ok rows);
        let* r = call_json env `GET "/api/v1/agents/bot/tokens" () in
        let l = expect "list" 200 r in
        Alcotest.(check (list string))
          "listed" [ id ]
          (List.map (fun j -> to_string (member "id" j)) (items l));
        Alcotest.(check bool)
          "no secret in the list" false
          (List.exists (fun j -> member "token" j <> `Null) (items l));
        Alcotest.(check (list string))
          "its maker" [ "owner@example.com" ]
          (List.map (fun j -> to_string (member "created_by" j)) (items l));
        (* A member who manages the agent cannot. *)
        let* _, mine, _ = add_user env ~email:"member@example.com" Member in
        let* () =
          Lwt_list.iter_s
            (fun (m, path) ->
              let+ status, _ =
                call env ~auth:(Token mine) m path
                  ~body:(`Assoc [ ("name", `String "x") ])
                  ()
              in
              Alcotest.(check int) path 403 status)
            [
              (`GET, "/api/v1/agents/bot/tokens");
              (`POST, "/api/v1/agents/bot/tokens");
              (`DELETE, "/api/v1/agents/bot/tokens/" ^ id);
            ]
        in
        (* The Web API does not take an agent token. *)
        let* status, _ =
          call env ~auth:(Token token) `GET "/api/v1/session" ()
        in
        Alcotest.(check int) "session route" 401 status;
        let* status, _ =
          call env ~auth:(Token token) `GET "/api/v1/vaults" ()
        in
        Alcotest.(check int) "user route" 401 status;
        let* r = call_json env `DELETE ("/api/v1/agents/bot/tokens/" ^ id) () in
        let _ = expect "revoked" 204 r in
        let+ r = call_json env `DELETE ("/api/v1/agents/bot/tokens/" ^ id) () in
        let _ = expect "gone" 404 r in
        ());
    test "removing an owner warns of the agent tokens they made" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* second, _, password =
          add_user env ~email:"second@example.com" Owner
        in
        let* p = ui env ~session `GET "/users" () in
        if contains p.text "agent token" then
          Alcotest.fail "a warning without agent tokens";
        (* The second owner makes two agent tokens. *)
        let* p =
          ui env `POST "/login"
            ~form:[ ("email", "second@example.com"); ("password", password) ]
            ()
        in
        let theirs = Option.get p.cookie in
        let* () =
          Lwt_list.iter_s
            (fun name ->
              let+ p =
                ui env ~session:theirs ~csrf:(Ui.csrf_of_token theirs) `POST
                  "/agents/claude/agent-tokens"
                  ~form:[ ("name", name); ("days", "") ]
                  ()
              in
              Alcotest.(check int) name 200 p.status)
            [ "one"; "two" ]
        in
        let* p = ui env ~session `GET "/users" () in
        check_contains "demote and delete" p.text
          "The 2 agent tokens they created are revoked too.";
        let* p = ui env ~session ~lang:"ja" `GET "/users" () in
        check_contains "ja" p.text "この人が作った agent トークン 2 件も失効します。";
        (* Giving up one's own role says "you". *)
        let* p = ui env ~session:theirs `GET "/users" () in
        check_contains "mine" p.text
          "The 2 agent tokens you created are revoked too.";
        let* _ =
          ui env ~session ~csrf `POST
            (Printf.sprintf "/users/%s/role" second.id)
            ~form:[ ("instance_role", "member") ]
            ()
        in
        let+ tokens = Store.list_agent_tokens env.store () in
        Alcotest.(check int)
          "revoked with the role" 0
          (List.length (Result.get_ok tokens)));
    test "removing an owner warns of the link URLs they made" (fun env ->
        let* session, _ = log_in env in
        let* second, _, password =
          add_user env ~email:"second@example.com" Owner
        in
        let* theirs, _ = ui_session env ~email:second.email ~password in
        let users ?lang session =
          let+ p = ui env ~session ?lang `GET "/users" () in
          p.text
        in
        let make hash seconds =
          Lwt.map
            (fun r -> ignore (Result.get_ok r))
            (Store.create_link_url env.store ~user_id:second.id ~token_hash:hash
               ~created_by:second.id
               ~expires_at:
                 (Option.get
                    (Ptime.add_span (Ptime_clock.now ())
                       (Ptime.Span.of_int_s seconds))))
        in
        let* () = make "expired" (-1) in
        let* text = users session in
        if contains text "unused link URL" then
          Alcotest.fail "a warning without a usable link URL";
        let* () = make "one" 60 in
        let* text = users session in
        check_contains "one" text
          "The unused link URL they created stops working too.";
        let* () = make "two" 60 in
        let* text = users session in
        check_contains "two" text
          "The 2 unused link URLs they created stop working too.";
        let* text = users ~lang:"ja" session in
        check_contains "ja" text "この人が作った未使用の結びつけ URL（2 件）も使えなくなります。";
        let* text = users theirs in
        check_contains "mine" text
          "The 2 unused link URLs you created stop working too.";
        (* With an agent token too, the confirmation says both. *)
        let* agent =
          Lwt.map Result.get_ok
            (Store.create_agent env.store ~name:"bot" ~description:"")
        in
        let* _ =
          Lwt.map Result.get_ok
            (Store.create_agent_token env.store ~agent_id:agent.id ~name:"prod"
               ~token_hash:"a1" ~created_by:second.id ~expires_at:None)
        in
        let+ text = users session in
        check_contains "both" text
          "data-hx-confirm=\"Delete the user second@example.com? The agent \
           token they created is revoked too. The 2 unused link URLs they \
           created stop working too.\"");
    test "an agent token is made and revoked on the agent's page" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/agents" [ ("name", "claude"); ("description", "") ] in
        let* p = ui env ~session `GET "/agents/claude" () in
        check_contains "the box" p.text "Agent tokens";
        let* p =
          post "/agents/claude/agent-tokens" [ ("name", "prod"); ("days", "") ]
        in
        Alcotest.(check int) "created" 200 p.status;
        check_contains "token" p.text "ks_agent_";
        check_contains "proxy" p.text
          "${AGENT_TOKEN}:&lt;vault&gt;@127.0.0.1:14322";
        let* p = ui env ~session `GET "/agents/claude" () in
        if contains p.text "ks_agent_" then
          Alcotest.fail "the token is shown again";
        check_contains "listed" p.text "prod";
        check_contains "its maker" p.text "by owner@example.com";
        let* tokens = Store.list_agent_tokens env.store () in
        let k = List.hd (Result.get_ok tokens) in
        Alcotest.(check bool) "no expiry" true (k.expires_at = None);
        let* p =
          post "/agents/claude/agent-tokens"
            [ ("name", "year"); ("days", "365") ]
        in
        Alcotest.(check int) "a year" 200 p.status;
        (* A member sees no agent tokens, and cannot make one. *)
        let* _, _, password = add_user env ~email:"member@example.com" Member in
        let* p =
          ui env `POST "/login"
            ~form:[ ("email", "member@example.com"); ("password", password) ]
            ()
        in
        let ms = Option.get p.cookie in
        let* p = ui env ~session:ms `GET "/agents/claude" () in
        Alcotest.(check int) "member sees the agent" 200 p.status;
        if contains p.text "prod" || contains p.text "agent-tokens" then
          Alcotest.fail "a member sees agent tokens";
        let* p =
          ui env ~session:ms ~csrf:(Ui.csrf_of_token ms) `POST
            "/agents/claude/agent-tokens"
            ~form:[ ("name", "mine") ]
            ()
        in
        Alcotest.(check int) "member cannot make one" 403 p.status;
        let* p =
          ui env ~session:ms ~csrf:(Ui.csrf_of_token ms) `POST
            (Printf.sprintf "/agents/claude/agent-tokens/%s/delete" k.id)
            ~form:[] ()
        in
        Alcotest.(check int) "member cannot revoke" 403 p.status;
        let* p =
          post (Printf.sprintf "/agents/claude/agent-tokens/%s/delete" k.id) []
        in
        Alcotest.(check int) "revoked" 303 p.status;
        let+ tokens = Store.list_agent_tokens env.store () in
        Alcotest.(check (list string))
          "left" [ "year" ]
          (List.map
             (fun (k : Store.agent_token) -> k.name)
             (Result.get_ok tokens)));
  ]

let meth_of = function
  | "GET" -> `GET
  | "POST" -> `POST
  | "PUT" -> `PUT
  | "PATCH" -> `PATCH
  | "DELETE" -> `DELETE
  | m -> Alcotest.failf "method %s" m

(* The least role of each route, written out: a change to a route's role
   changes this list too. "public" needs no token; "session" takes a run token
   or any user's API token; "vault <role>" a member of the vault in the path
   with that role or more, and "or owner" any owner too. *)
let expected_api_routes =
  [
    ("GET", "/healthz", "public");
    ("GET", "/api/v1/ca.pem", "public");
    ("GET", "/api/v1/session", "public");
    ("GET", "/api/v1/catalog", "user or agent");
    ("POST", "/api/v1/session/proposals", "agent");
    ("GET", "/api/v1/session/proposals/{id}", "agent");
    ("GET", "/api/v1/users", "owner");
    ("POST", "/api/v1/users", "owner");
    ("GET", "/api/v1/users/{id}", "owner");
    ("PATCH", "/api/v1/users/{id}", "owner");
    ("DELETE", "/api/v1/users/{id}", "owner");
    ("DELETE", "/api/v1/users/{id}/identities/{identity}", "owner");
    ("POST", "/api/v1/users/{id}/link-urls", "owner");
    ("GET", "/api/v1/link-urls", "owner");
    ("DELETE", "/api/v1/link-urls/{id}", "owner");
    ("GET", "/api/v1/me/identities", "no-access");
    ("DELETE", "/api/v1/me/identities/{id}", "no-access");
    ("PUT", "/api/v1/me/password", "no-access");
    ("GET", "/api/v1/tokens", "no-access");
    ("POST", "/api/v1/tokens", "public");
    ("DELETE", "/api/v1/tokens/{id}", "no-access");
    ("GET", "/api/v1/vaults", "no-access");
    ("POST", "/api/v1/vaults", "member");
    ("GET", "/api/v1/vaults/{vault}", "vault proxy or owner");
    ("PATCH", "/api/v1/vaults/{vault}", "vault admin");
    ("DELETE", "/api/v1/vaults/{vault}", "vault admin or owner");
    ("GET", "/api/v1/vaults/{vault}/credentials", "vault proxy");
    ("PUT", "/api/v1/vaults/{vault}/credentials/{key}", "vault member");
    ("DELETE", "/api/v1/vaults/{vault}/credentials/{key}", "vault member");
    ("GET", "/api/v1/vaults/{vault}/services", "vault proxy");
    ("POST", "/api/v1/vaults/{vault}/services", "vault member");
    ("GET", "/api/v1/vaults/{vault}/services/{service}", "vault proxy");
    ("PUT", "/api/v1/vaults/{vault}/services/{service}", "vault member");
    ("DELETE", "/api/v1/vaults/{vault}/services/{service}", "vault member");
    ("GET", "/api/v1/vaults/{vault}/members", "vault proxy or owner");
    ("GET", "/api/v1/vaults/{vault}/members/{user}", "vault proxy or owner");
    ("PUT", "/api/v1/vaults/{vault}/members/{user}", "vault admin or owner");
    ("DELETE", "/api/v1/vaults/{vault}/members/{user}", "vault admin or owner");
    ("GET", "/api/v1/vaults/{vault}/logs", "vault proxy");
    ("GET", "/api/v1/vaults/{vault}/audit", "vault admin");
    ("GET", "/api/v1/vaults/{vault}/proposals", "vault member");
    ("GET", "/api/v1/vaults/{vault}/proposals/{id}", "vault member");
    ("GET", "/api/v1/agents", "member");
    ("POST", "/api/v1/agents", "member");
    ("GET", "/api/v1/agents/{agent}", "member");
    ("PATCH", "/api/v1/agents/{agent}", "member, manages the agent");
    ("DELETE", "/api/v1/agents/{agent}", "member, manages the agent");
    ("GET", "/api/v1/agents/{agent}/vaults", "member");
    ( "PUT",
      "/api/v1/agents/{agent}/vaults/{vault}",
      "vault member, manages the agent" );
    ("DELETE", "/api/v1/agents/{agent}/vaults/{vault}", "vault member");
    ("GET", "/api/v1/sessions", "no-access");
    ("POST", "/api/v1/sessions", "session, in the vault");
    ("DELETE", "/api/v1/sessions/{id}", "session, may revoke");
    ("GET", "/api/v1/agents/{agent}/tokens", "owner");
    ("POST", "/api/v1/agents/{agent}/tokens", "owner");
    ("DELETE", "/api/v1/agents/{agent}/tokens/{id}", "owner");
    ("GET", "/api/v1/run-tokens", "no-access");
    ("POST", "/api/v1/run-tokens", "no-access, in the vault");
    ("DELETE", "/api/v1/run-tokens/{id}", "no-access, may revoke");
    ("PUT", "/api/v1/master-password", "owner");
    ("GET", "/api/v1/settings", "owner");
    ("PATCH", "/api/v1/settings", "owner");
    ("GET", "/api/v1/audit", "owner");
  ]

let expected_ui_routes =
  [
    ("POST", "/logout", "no-access");
    ("GET", "/vaults", "no-access");
    ("POST", "/vaults", "member");
    ("GET", "/vaults/:vault", "vault proxy");
    ("GET", "/vaults/:vault/services", "vault proxy");
    ("POST", "/vaults/:vault/services", "vault member");
    ("GET", "/vaults/:vault/services/new", "vault member");
    ("GET", "/vaults/:vault/services/:service/edit", "vault member");
    ("POST", "/vaults/:vault/services/:service", "vault member");
    ("POST", "/vaults/:vault/services/:service/toggle", "vault member");
    ("POST", "/vaults/:vault/services/:service/delete", "vault member");
    ("GET", "/vaults/:vault/credentials", "vault proxy");
    ("POST", "/vaults/:vault/credentials", "vault member");
    ("POST", "/vaults/:vault/credentials/oauth", "vault member");
    ("POST", "/vaults/:vault/credentials/connect", "vault member");
    ("POST", "/vaults/:vault/credentials/:key/delete", "vault member");
    ("GET", "/vaults/:vault/agents", "vault proxy");
    ("POST", "/vaults/:vault/agents", "vault member, manages the agent");
    ("POST", "/vaults/:vault/agents/:agent/delete", "vault member");
    ("GET", "/vaults/:vault/log", "vault proxy");
    ("GET", "/vaults/:vault/log/rows", "vault proxy");
    ("GET", "/vaults/:vault/members", "vault proxy or owner");
    ("POST", "/vaults/:vault/members", "vault admin or owner");
    ("POST", "/vaults/:vault/members/:user/delete", "vault admin or owner");
    ("GET", "/vaults/:vault/proposals", "vault member");
    ("GET", "/vaults/:vault/proposals/:id", "vault member");
    ("POST", "/vaults/:vault/proposals/:id/approve", "vault member");
    ("POST", "/vaults/:vault/proposals/:id/connected", "vault member");
    ("POST", "/vaults/:vault/proposals/:id/reject", "vault member");
    ("GET", "/vaults/:vault/activity", "vault admin");
    ("GET", "/vaults/:vault/settings", "vault admin");
    ("POST", "/vaults/:vault/settings", "vault admin");
    ("POST", "/vaults/:vault/delete", "vault admin or owner");
    ("GET", "/agents", "member");
    ("POST", "/agents", "member");
    ("GET", "/agents/:agent", "member");
    ( "POST",
      "/agents/:agent/sessions",
      "member, manages the agent, in the vault" );
    ( "POST",
      "/agents/:agent/sessions/:id/revoke",
      "member, manages the agent, may revoke" );
    ( "POST",
      "/agents/:agent/run-tokens",
      "member, manages the agent, in the vault" );
    ("POST", "/agents/:agent/agent-tokens", "owner, manages the agent");
    ( "POST",
      "/agents/:agent/agent-tokens/:id/delete",
      "owner, manages the agent" );
    ( "POST",
      "/agents/:agent/run-tokens/:id/delete",
      "member, manages the agent, may revoke" );
    ("POST", "/agents/:agent/delete", "member, manages the agent");
    ("GET", "/users", "owner");
    ("POST", "/users", "owner");
    ("GET", "/users/:id", "owner");
    ("POST", "/users/:id/role", "owner");
    ("POST", "/users/:id/delete", "owner");
    ("POST", "/users/:id/link-url", "owner");
    ("POST", "/users/:id/link-urls/:link/delete", "owner");
    ("POST", "/users/:id/identities/:identity/delete", "owner");
    ("GET", "/account", "no-access");
    ("POST", "/account/password", "no-access");
    ("POST", "/account/identities", "no-access");
    ("POST", "/account/identities/:id/delete", "no-access");
    ("POST", "/account/tokens", "no-access");
    ("POST", "/account/tokens/:id/delete", "no-access");
    ("GET", "/audit", "owner");
    ("GET", "/settings", "owner");
    ("POST", "/settings/logs", "owner");
    ("POST", "/settings/audit", "owner");
    ("POST", "/settings/master-password", "owner");
    ("POST", "/reauth", "no-access");
    ("POST", "/reauth/oidc", "no-access");
    ("POST", "/reauth/finish", "no-access");
  ]

let vault_need role owners =
  Printf.sprintf "vault %s%s"
    (Role.string_of_vault role)
    (if owners then " or owner" else "")

(* What the handler checks besides, after a comma. *)
let expected_names l =
  String.concat ""
    (List.map
       (function
         | Store.An_agent -> ", manages the agent"
         | A_vault -> ", in the vault"
         | A_maker -> ", may revoke")
       l)

(* A need without what the handler checks. *)
let of_route need = List.hd (String.split_on_char ',' need)

let rec auth_name : Api.auth -> string = function
  | Public -> "public"
  | Session -> "session"
  | User_or_agent -> "user or agent"
  | Agent -> "agent"
  | Instance r -> Role.string_of_instance r
  | Vault { role; owners } -> vault_need role owners
  | And_handler (auth, l) -> auth_name auth ^ expected_names l

let rec need_name : Ui.need -> string = function
  | Instance r -> Role.string_of_instance r
  | Vault { role; owners } -> vault_need role owners
  | And_handler (need, l) -> need_name need ^ expected_names l

let sorted l = List.sort compare l

(* What a written need says of a caller: [`Yes], or the refusal it gets. *)
type verdict = Yes | Forbidden | Hidden

let judge need ~instance ~vault =
  let need = of_route need in
  match String.split_on_char ' ' need with
  | [ "vault"; role ] | [ "vault"; role; "or"; "owner" ] -> (
      let role = Result.get_ok (Role.vault_of_string role) in
      let owners = String.ends_with ~suffix:"or owner" need in
      match vault with
      | Some r when Role.vault_at_least role r -> Yes
      | _ when owners && instance = Role.Owner -> Yes
      | Some _ -> Forbidden
      | None -> Hidden)
  | _ ->
      if
        Role.instance_at_least
          (Result.get_ok (Role.instance_of_string need))
          instance
      then Yes
      else Forbidden

(* The vault of the matrix, "main": made again whenever a call deleted it,
   with its members. *)
let matrix_vault env members =
  let* r = Store.get_vault env.store "main" in
  match r with
  | Ok v -> Lwt.return v
  | Error _ ->
      let* v =
        Store.create_vault env.store ~name:"main" ~policy:Deny
        |> Lwt.map Result.get_ok
      in
      let+ () =
        Lwt_list.iter_s
          (fun ((u : Store.user), role) ->
            Store.set_member env.store ~vault_id:v.id ~user_id:u.id ~role
              ~created_by:None
            |> Lwt.map (fun r -> ignore (Result.get_ok r)))
          members
      in
      v

(* A path of the route: the vault is "main", and every other parameter an
   object that does not exist, so that a caller that may use the route gets
   404 or 422, never 401 or 403. *)
let matrix_path path =
  String.split_on_char '/' path
  |> List.map (fun seg ->
      match seg with
      | "{vault}" | ":vault" -> "main"
      | seg ->
          let n = String.length seg in
          if n > 0 && (seg.[0] = '{' || seg.[0] = ':') then "nope" else seg)
  |> String.concat "/"

let role_tests =
  [
    test "the route tables are the written ones" (fun _ ->
        Alcotest.(check (list (triple string string string)))
          "API"
          (sorted expected_api_routes)
          (sorted
             (List.map (fun (m, p, a) -> (m, p, auth_name a)) Api.route_auth));
        Alcotest.(check (list (triple string string string)))
          "UI"
          (sorted expected_ui_routes)
          (sorted
             (List.map (fun (m, p, n) -> (m, p, need_name n)) Ui.route_roles));
        Lwt.return_unit);
    test "every route of the API, for every role and token" (fun env ->
        let* owner = owner_id env in
        let* owner = Store.get_user env.store owner |> Lwt.map Result.get_ok in
        let* outsider, outsider_token, _ =
          add_user env ~email:"owner2@example.com" Owner
        in
        let* admin, admin_token, _ =
          add_user env ~email:"admin@example.com" Member
        in
        let* vmember, vmember_token, _ =
          add_user env ~email:"vmember@example.com" Member
        in
        let* proxy, proxy_token, _ =
          add_user env ~email:"proxy@example.com" No_access
        in
        let* _, member_token, _ =
          add_user env ~email:"member@example.com" Member
        in
        let* _, nobody, _ =
          add_user env ~email:"nobody@example.com" No_access
        in
        ignore outsider;
        let members =
          [
            (owner, Role.Admin);
            (admin, Role.Admin);
            (vmember, Role.Member);
            (proxy, Role.Proxy);
          ]
        in
        let* _ = matrix_vault env members in
        let* r =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let _ = expect "agent" 201 r in
        let* r = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let _ = expect "grant" 204 r in
        let agent_vault =
          `Assoc [ ("agent", `String "bot"); ("vault", `String "main") ]
        in
        let* r =
          call_json env `POST "/api/v1/run-tokens"
            ~body:
              (`Assoc
                 [
                   ("name", `String "ci");
                   ("agent", `String "bot");
                   ("vault", `String "main");
                 ])
            ()
        in
        let run = to_string (member "token" (expect "run token" 201 r)) in
        let* r = call_json env `POST "/api/v1/sessions" ~body:agent_vault () in
        let session = to_string (member "token" (expect "session" 201 r)) in
        let callers =
          [
            ( "owner and admin",
              Token env.token,
              `User (Role.Owner, Some Role.Admin) );
            ("owner", Token outsider_token, `User (Role.Owner, None));
            ( "admin",
              Token admin_token,
              `User ((Role.Member : Role.instance), Some Role.Admin) );
            ( "vault member",
              Token vmember_token,
              `User ((Role.Member : Role.instance), Some Role.Member) );
            ("proxy", Token proxy_token, `User (Role.No_access, Some Role.Proxy));
            ( "member",
              Token member_token,
              `User ((Role.Member : Role.instance), None) );
            ("no-access", Token nobody, `User (Role.No_access, None));
            ("run token", Token run, `Run);
            ("session token", Token session, `Session);
            ("no token", Anonymous, `Agent);
          ]
        in
        (* Deleting the vault ends the run token and the session: last, with
           the callers who may delete it last. *)
        let deletes (m, p, _) = m = "DELETE" && p = "/api/v1/vaults/{vault}" in
        let routes =
          List.filter (fun r -> not (deletes r)) expected_api_routes
          @ List.filter deletes expected_api_routes
        in
        let checked = ref 0 in
        let* () =
          Lwt_list.iter_s
            (fun ((m, path, need) as route) ->
              Lwt_list.iter_s
                (fun (who, token, kind) ->
                  let verdict =
                    match (of_route need, kind) with
                    | "public", _ -> None
                    | "session", (`User _ | `Run) -> Some Yes
                    | "user or agent", (`User _ | `Session) -> Some Yes
                    | "agent", `Session -> Some Yes
                    | "agent", (`User _ | `Run) -> Some Forbidden
                    | need, `User (instance, vault) ->
                        Some (judge need ~instance ~vault)
                    | _, (`Run | `Agent | `Session) -> Some Forbidden
                  in
                  match verdict with
                  | None -> Lwt.return_unit
                  | Some verdict -> (
                      incr checked;
                      let* _ = matrix_vault env members in
                      let target = matrix_path path in
                      let body =
                        match m with
                        | "POST" | "PUT" | "PATCH" -> Some (`Assoc [])
                        | _ -> None
                      in
                      let+ status, j =
                        call_json env ~auth:token (meth_of m) target ?body ()
                      in
                      let what = Printf.sprintf "%s %s as %s" m path who in
                      let message =
                        match j with
                        | `Assoc l -> (
                            match List.assoc_opt "message" l with
                            | Some (`String s) -> s
                            | _ -> "")
                        | _ -> ""
                      in
                      let hidden = status = 404 && message = "vault main" in
                      let refused = status = 401 || status = 403 || hidden in
                      let show () =
                        Printf.sprintf "%d %s" status (Yojson.Safe.to_string j)
                      in
                      match verdict with
                      | Yes when refused ->
                          Alcotest.failf "%s: refused with %s" what (show ())
                      | Yes -> ()
                      | _ when not refused ->
                          Alcotest.failf "%s: allowed with %s" what (show ())
                      | _ when kind = `Agent || kind = `Session ->
                          Alcotest.(check int) what 401 status
                      | Forbidden -> Alcotest.(check int) what 403 status
                      | Hidden ->
                          Alcotest.(check bool)
                            (what ^ ": not found") true hidden))
                (if deletes route then List.rev callers else callers))
            routes
        in
        (* 59 routes that need a token, by 10 callers. *)
        Alcotest.(check int) "calls" 590 !checked;
        Lwt.return_unit);
    test "a new user has no access unless given a role" (fun env ->
        let create email extra =
          call_json env `POST "/api/v1/users"
            ~body:
              (`Assoc
                 ([
                    ("email", `String email);
                    ("password", `String "a long password 1");
                  ]
                 @ extra))
            ()
        in
        let role j = to_string (member "instance_role" j) in
        let* r = create "a@example.com" [] in
        let a = expect "default" 201 r in
        Alcotest.(check string) "default" "no-access" (role a);
        let* r =
          create "b@example.com" [ ("instance_role", `String "member") ]
        in
        Alcotest.(check string) "member" "member" (role (expect "member" 201 r));
        let* r =
          create "c@example.com" [ ("instance_role", `String "admin") ]
        in
        let _ = expect "unknown role" 422 r in
        let id = to_string (member "id" a) in
        let* r =
          call_json env `PATCH ("/api/v1/users/" ^ id)
            ~body:(`Assoc [ ("instance_role", `String "owner") ])
            ()
        in
        Alcotest.(check string) "promoted" "owner" (role (expect "patch" 200 r));
        let* r =
          call_json env `PATCH ("/api/v1/users/" ^ id) ~body:(`Assoc []) ()
        in
        let _ = expect "no role" 422 r in
        let* r = call_json env `GET ("/api/v1/users/" ^ id) () in
        Alcotest.(check string) "kept" "owner" (role (expect "get" 200 r));
        Lwt.return_unit);
    test "the last owner keeps the role" (fun env ->
        let* owner = owner_id env in
        let* r =
          call_json env `PATCH ("/api/v1/users/" ^ owner)
            ~body:(`Assoc [ ("instance_role", `String "member") ])
            ()
        in
        let _ = expect "demote" 409 r in
        let* r = call_json env `DELETE ("/api/v1/users/" ^ owner) () in
        let _ = expect "delete" 409 r in
        Lwt.return_unit);
    test "a role takes effect on the token's next request" (fun env ->
        let* u, token, _ = add_user env ~email:"o@example.com" Owner in
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/users" () in
        let _ = expect "owner" 200 r in
        let* r =
          call_json env `PATCH ("/api/v1/users/" ^ u.id)
            ~body:(`Assoc [ ("instance_role", `String "member") ])
            ()
        in
        let _ = expect "demote" 200 r in
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/users" () in
        let j = expect "member" 403 r in
        Alcotest.(check string)
          "message" "this needs the owner role on the instance"
          (to_string (member "message" j));
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/tokens" () in
        let _ = expect "own tokens" 200 r in
        Lwt.return_unit);
    test "vaults are listed for their members" (fun env ->
        let* u, token, _ = add_user env ~email:"m@example.com" Member in
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let names r =
          List.map (fun v -> to_string (member "name" v)) (items r)
        in
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/vaults" () in
        Alcotest.(check (list string))
          "member" []
          (names (expect "member" 200 r));
        let* r = call_json env `GET "/api/v1/vaults" () in
        Alcotest.(check (list string))
          "owner" [ "main" ]
          (names (expect "owner" 200 r));
        let* () =
          Lwt.map Result.get_ok
            (Store.create_vault env.store ~created_by:u.id ~name:"theirs"
               ~policy:Deny)
          |> Lwt.map ignore
        in
        let* r = call_json env ~auth:(Token token) `GET "/api/v1/vaults" () in
        Alcotest.(check (list string))
          "member of" [ "theirs" ]
          (names (expect "member of" 200 r));
        Lwt.return_unit);
    test "every page of the UI, for every role" (fun env ->
        let* owner = owner_id env in
        let* owner = Store.get_user env.store owner |> Lwt.map Result.get_ok in
        let* _, _, outsider_password =
          add_user env ~email:"owner2@example.com" Owner
        in
        let* admin, _, admin_password =
          add_user env ~email:"admin@example.com" Member
        in
        let* vmember, _, vmember_password =
          add_user env ~email:"vmember@example.com" Member
        in
        let* proxy, _, proxy_password =
          add_user env ~email:"proxy@example.com" No_access
        in
        let* _, _, member_password =
          add_user env ~email:"member@example.com" Member
        in
        let* _, _, nobody_password =
          add_user env ~email:"nobody@example.com" No_access
        in
        let members =
          [
            (owner, Role.Admin);
            (admin, Role.Admin);
            (vmember, Role.Member);
            (proxy, Role.Proxy);
          ]
        in
        let session_of email password =
          let+ p =
            ui env `POST "/login"
              ~form:[ ("email", email); ("password", password) ]
              ()
          in
          Alcotest.(check int) ("login " ^ email) 303 p.status;
          let s = Option.get p.cookie in
          (s, Ui.csrf_of_token s)
        in
        let user email password instance vault =
          let+ s = session_of email password in
          (email, s, instance, vault)
        in
        let* users =
          Lwt_list.map_s Fun.id
            [
              user "owner@example.com" owner_password Role.Owner
                (Some Role.Admin);
              user "owner2@example.com" outsider_password Role.Owner None;
              user "admin@example.com" admin_password
                (Role.Member : Role.instance)
                (Some Role.Admin);
              user "vmember@example.com" vmember_password
                (Role.Member : Role.instance)
                (Some Role.Member);
              user "proxy@example.com" proxy_password Role.No_access
                (Some Role.Proxy);
              user "member@example.com" member_password
                (Role.Member : Role.instance)
                None;
              user "nobody@example.com" nobody_password Role.No_access None;
            ]
        in
        (* Logging out ends the session: last. *)
        let routes =
          List.filter (fun (_, p, _) -> p <> "/logout") expected_ui_routes
          @ List.filter (fun (_, p, _) -> p = "/logout") expected_ui_routes
        in
        let checked = ref 0 in
        let* () =
          Lwt_list.iter_s
            (fun (m, path, need) ->
              Lwt_list.iter_s
                (fun (who, (session, csrf), instance, vault) ->
                  incr checked;
                  let verdict = judge need ~instance ~vault in
                  let* _ = matrix_vault env members in
                  let target = matrix_path path in
                  let+ p =
                    match m with
                    | "GET" -> ui env ~session `GET target ()
                    | _ -> ui env ~session ~csrf `POST target ~form:[] ()
                  in
                  let what = Printf.sprintf "%s %s as %s" m path who in
                  let hidden =
                    p.status = 404 && contains p.text "vault main not found"
                  in
                  match verdict with
                  | Yes when p.status = 403 || hidden ->
                      Alcotest.failf "%s: refused with %d" what p.status
                  | Yes -> ()
                  | Forbidden -> Alcotest.(check int) what 403 p.status
                  | Hidden when instance = Role.Owner ->
                      Alcotest.(check int) what 403 p.status;
                      check_contains what p.text "Join as an admin"
                  | Hidden ->
                      Alcotest.(check bool) (what ^ ": not found") true hidden)
                users)
            routes
        in
        (* 65 pages by 7 users. *)
        Alcotest.(check int) "calls" 455 !checked;
        Lwt.return_unit);
    test "the UI shows each role only what it can do" (fun env ->
        let* _, _, member_password =
          add_user env ~email:"member@example.com" Member
        in
        let* _, _, nobody_password =
          add_user env ~email:"nobody@example.com" No_access
        in
        let page email password target =
          let* p =
            ui env `POST "/login"
              ~form:[ ("email", email); ("password", password) ]
              ()
          in
          let session = Option.get p.cookie in
          ui env ~session `GET target ()
        in
        let* p = page "member@example.com" member_password "/vaults" in
        check_contains "agents for a member" p.text {|href="/agents"|};
        check_contains "empty list" p.text "You are not a member of any vault";
        Alcotest.(check bool)
          "no users" false
          (contains p.text {|href="/users"|});
        Alcotest.(check bool)
          "no settings" false
          (contains p.text {|href="/settings"|});
        check_contains "new vault" p.text {|action="/vaults"|};
        let* p = page "nobody@example.com" nobody_password "/vaults" in
        Alcotest.(check bool)
          "no agents" false
          (contains p.text {|href="/agents"|});
        Alcotest.(check bool)
          "no new vault" false
          (contains p.text {|action="/vaults"|});
        check_contains "hint" p.text "can add you to a vault";
        let* p = page "nobody@example.com" nobody_password "/users" in
        Alcotest.(check int) "users refused" 403 p.status;
        check_contains "why" p.text "Your role does not allow this page";
        let* p = page "owner@example.com" owner_password "/users" in
        check_contains "role column" p.text "No access";
        check_contains "role form" p.text {|name="instance_role"|};
        Alcotest.(check bool)
          "an owner's own vault list" false
          (contains p.text "You are not a member of any vault");
        Lwt.return_unit);
    test "a proxy sees an OAuth credential's type, a member its state"
      (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        ignore (expect "vault" 201 r);
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let* r =
          Store.set_oauth_credential env.store ~vault_id:v.id ~key:"OAUTH_TOKEN"
            ~ciphertext:"access-0"
            ~client:
              {
                token_url = "https://auth.example.com/token";
                client_id = "client-1";
                token_auth = `Basic;
                scopes = Some "read";
              }
            ~secrets:{ client_secret = None; refresh_token = "refresh-0" }
            ~expires_at:None
        in
        Result.get_ok r;
        let* r =
          Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"OAUTH_TOKEN"
        in
        let s = Option.get (Result.get_ok r) in
        let* r =
          Store.fail_refresh env.store ~credential_id:s.credential_id
            ~generation:s.generation ~error:"invalid_grant" ~stop:true
            ~retry_at:None ~now:(Ptime_clock.now ())
        in
        ignore (Result.get_ok r);
        let* users =
          Lwt_list.map_s
            (fun (email, role) ->
              let* u, token, password = add_user env ~email Member in
              let+ r =
                Store.set_member env.store ~vault_id:v.id ~user_id:u.id ~role
                  ~created_by:None
              in
              ignore (Result.get_ok r);
              (email, token, password, role <> Role.Proxy))
            [
              ("proxy@example.com", Role.Proxy);
              ("vmember@example.com", Role.Member);
              ("admin@example.com", Role.Admin);
            ]
        in
        Lwt_list.iter_s
          (fun (email, token, password, details) ->
            let* r =
              call_json env ~auth:(Token token) `GET
                "/api/v1/vaults/main/credentials" ()
            in
            let c = List.hd (items (expect email 200 r)) in
            Alcotest.(check string)
              (email ^ ": type") "oauth"
              (to_string (member "type" c));
            Alcotest.(check bool)
              (email ^ ": details") details
              (member "oauth" c <> `Null);
            Alcotest.(check bool)
              (email ^ ": no client in the API")
              details
              (contains (Yojson.Safe.to_string c) "client-1");
            let* p =
              ui env `POST "/login"
                ~form:[ ("email", email); ("password", password) ]
                ()
            in
            let session = Option.get p.cookie in
            let+ p = ui env ~session `GET "/vaults/main/credentials" () in
            check_contains (email ^ ": the key") p.text "OAUTH_TOKEN";
            check_contains (email ^ ": the type") p.text "OAuth";
            Alcotest.(check bool)
              (email ^ ": the state") details
              (contains p.text "Refresh stopped: invalid_grant");
            Alcotest.(check bool)
              (email ^ ": set again") details
              (contains p.text "?oauth=OAUTH_TOKEN#new-oauth"))
          users);
    test "an owner sees inside a vault only after joining it" (fun env ->
        let* _, token, _ = add_user env ~email:"carol@example.com" Owner in
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let as_carol m target ?body () =
          call_json env ~auth:(Token token) m target ?body ()
        in
        let* r = as_carol `GET "/api/v1/vaults" () in
        Alcotest.(check int)
          "listed" 1
          (List.length (items (expect "list" 200 r)));
        let* r = as_carol `GET "/api/v1/vaults/main" () in
        let _ = expect "its name" 200 r in
        let* r = as_carol `GET "/api/v1/vaults/main/members" () in
        let _ = expect "its members" 200 r in
        let* r = as_carol `GET "/api/v1/vaults/main/services" () in
        let _ = expect "not inside" 404 r in
        let* r = as_carol `GET "/api/v1/agents/nope/vaults" () in
        let _ = expect "no such agent" 404 r in
        let* r =
          as_carol `PUT "/api/v1/vaults/main/members/carol@example.com"
            ~body:(`Assoc [ ("role", `String "admin") ])
            ()
        in
        let j = expect "join" 200 r in
        Alcotest.(check string) "admin" "admin" (to_string (member "role" j));
        let* r = as_carol `GET "/api/v1/vaults/main/services" () in
        let _ = expect "inside" 200 r in
        let* r =
          as_carol `PUT "/api/v1/vaults/main/members/carol@example.com"
            ~body:(`Assoc [ ("role", `String "owner") ])
            ()
        in
        let _ = expect "unknown role" 422 r in
        let* r =
          as_carol `PUT "/api/v1/vaults/main/members/nobody@example.com"
            ~body:(`Assoc [ ("role", `String "member") ])
            ()
        in
        let _ = expect "unknown user" 404 r in
        (* A proxy learns nothing about who has an account. *)
        let* _, proxy, _ = add_user env ~email:"p@example.com" No_access in
        let* _ = add_user env ~email:"q@example.com" No_access in
        let* r =
          as_carol `PUT "/api/v1/vaults/main/members/p@example.com"
            ~body:(`Assoc [ ("role", `String "proxy") ])
            ()
        in
        let _ = expect "a proxy" 200 r in
        let as_proxy target =
          let+ r = call_json env ~auth:(Token proxy) `GET target () in
          Yojson.Safe.to_string (expect target 404 r)
        in
        let* nobody =
          as_proxy "/api/v1/vaults/main/members/nobody@example.com"
        in
        let* someone = as_proxy "/api/v1/vaults/main/members/q@example.com" in
        Alcotest.(check string) "the same answer" someone nobody;
        Alcotest.(check bool)
          "as a member" true
          (contains nobody {|"message":"member"|});
        let* r =
          as_carol `DELETE "/api/v1/vaults/main/members/carol@example.com" ()
        in
        let _ = expect "leave" 204 r in
        let* r = as_carol `GET "/api/v1/vaults/main/services" () in
        let _ = expect "outside again" 404 r in
        let* r = as_carol `DELETE "/api/v1/vaults/main" () in
        let _ = expect "an owner deletes it" 204 r in
        Lwt.return_unit);
    test "a run token works only while its maker is in the vault" (fun env ->
        let* owner = owner_id env in
        (* As after an upgrade: a vault with no members, and run tokens made
           before roles, by an owner and by nobody. *)
        let* v =
          Lwt.map Result.get_ok
            (Store.create_vault env.store ~name:"main" ~policy:Deny)
        in
        let* a =
          Lwt.map Result.get_ok
            (Store.create_agent env.store ~name:"bot" ~description:"")
        in
        let* () =
          Lwt.map Result.get_ok
            (Store.grant env.store ~agent_id:a.id ~vault_id:v.id)
        in
        let old_token created_by =
          let token = Crypto.new_token Crypto.Run in
          let+ r =
            Store.in_transaction env.store (fun (module C) ->
                C.exec
                  Caqti_request.Infix.(
                    (Caqti_type.(t5 string string string string (option string))
                    ->. Caqti_type.unit)
                      {|INSERT INTO run_tokens (id, name, agent_id, vault_id,
                          token_hash, created_by, created_at)
                        VALUES (?, 'old', ?, ?, ?, ?, '2026-12-01T00:00:00.000000Z')|})
                  ( Store.new_id (),
                    a.id,
                    v.id,
                    Crypto.hash_token token,
                    created_by ))
          in
          Result.get_ok r;
          token
        in
        let* by_owner = old_token (Some owner) in
        let* by_nobody = old_token None in
        let new_session token status =
          let+ r =
            call_json env ~auth:(Token token) `POST "/api/v1/sessions"
              ~body:(`Assoc []) ()
          in
          expect "session" status r
        in
        let* j = new_session by_owner 403 in
        Alcotest.(check string)
          "why" "the user who made this run token is not a member of vault main"
          (to_string (member "message" j));
        let* _ = new_session by_nobody 403 in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/members/owner@example.com"
            ~body:(`Assoc [ ("role", `String "admin") ])
            ()
        in
        let _ = expect "the owner joins" 200 r in
        let* _ = new_session by_owner 201 in
        let+ _ = new_session by_nobody 403 in
        ());
    test "a member manages only the agents of its vaults" (fun env ->
        let* m, token, m_password =
          add_user env ~email:"m@example.com" Member
        in
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "theirs") ])
            ()
        in
        let* r =
          call_json env ~auth:(Token token) `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "mine") ])
            ()
        in
        let _ = expect "a member makes a vault" 201 r in
        let agent name =
          let* r =
            call_json env ~auth:(Token token) `POST "/api/v1/agents"
              ~body:(`Assoc [ ("name", `String name) ])
              ()
          in
          let _ = expect name 201 r in
          Lwt.return_unit
        in
        let* () = agent "both" in
        let* () = agent "own" in
        let* () = agent "free" in
        let grant ?(auth = Token env.token) ?(status = 204) a v =
          let* r =
            call_json env ~auth `PUT
              (Printf.sprintf "/api/v1/agents/%s/vaults/%s" a v)
              ()
          in
          let _ = expect ("grant " ^ a ^ " " ^ v) status r in
          Lwt.return_unit
        in
        (* The owner created "theirs", and joined it as its admin. *)
        let* () = grant "both" "theirs" in
        (* Giving access to an agent one does not manage is refused: the
           agent has access to "theirs", which m is not a member of. *)
        let* () = grant ~auth:(Token token) ~status:403 "both" "mine" in
        let* r = call_json env `GET "/api/v1/agents/both" () in
        let _ = expect "its maker still reads it" 200 r in
        let* m_session, m_csrf =
          let+ p =
            ui env `POST "/login"
              ~form:[ ("email", "m@example.com"); ("password", m_password) ]
              ()
          in
          let s = Option.get p.cookie in
          (s, Ui.csrf_of_token s)
        in
        let* p = ui env ~session:m_session `GET "/vaults/mine/agents" () in
        Alcotest.(check bool)
          "not offered" false
          (contains p.text "value=\"both\"");
        check_contains "its own offered" p.text "value=\"own\"";
        let* p =
          ui env ~session:m_session ~csrf:m_csrf `POST "/vaults/mine/agents"
            ~form:[ ("agent", "both") ]
            ()
        in
        Alcotest.(check int) "the UI refuses too" 403 p.status;
        (* Taking access away needs only the target vault: m lets the owner
           in, the owner gives the access, and m takes it away. *)
        let* r =
          call_json env ~auth:(Token token) `PUT
            "/api/v1/vaults/mine/members/owner@example.com"
            ~body:(`Assoc [ ("role", `String "member") ])
            ()
        in
        let _ = expect "the owner joins mine" 200 r in
        let* () = grant "both" "mine" in
        let* r =
          call_json env ~auth:(Token token) `DELETE
            "/api/v1/agents/both/vaults/mine" ()
        in
        let _ = expect "revoke" 204 r in
        let* () = grant ~auth:(Token token) "own" "mine" in
        let* r =
          call_json env `POST "/api/v1/run-tokens"
            ~body:
              (`Assoc
                 [
                   ("name", `String "ci");
                   ("agent", `String "both");
                   ("vault", `String "theirs");
                 ])
            ()
        in
        let run = to_string (member "token" (expect "run token" 201 r)) in
        let* r =
          call_json env `POST "/api/v1/sessions"
            ~body:
              (`Assoc [ ("agent", `String "both"); ("vault", `String "theirs") ])
            ()
        in
        let session = to_string (member "token" (expect "session" 201 r)) in
        let as_m meth target ?body () =
          call_json env ~auth:(Token token) meth target ?body ()
        in
        let* r = as_m `GET "/api/v1/agents" () in
        Alcotest.(check (list string))
          "listed" [ "free"; "own" ]
          (List.map
             (fun a -> to_string (member "name" a))
             (items (expect "list" 200 r)));
        let* r = as_m `GET "/api/v1/agents/both" () in
        let _ = expect "get" 403 r in
        let* r =
          as_m `PATCH "/api/v1/agents/both"
            ~body:(`Assoc [ ("name", `String "renamed") ])
            ()
        in
        let _ = expect "rename" 403 r in
        let* r = as_m `DELETE "/api/v1/agents/both" () in
        let _ = expect "delete" 403 r in
        let* r = as_m `GET "/api/v1/agents/both/vaults" () in
        let _ = expect "its vaults" 403 r in
        let* r =
          call_json env ~auth:(Token session) `GET "/api/v1/session" ()
        in
        let _ = expect "the session lives" 200 r in
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/sessions"
            ~body:(`Assoc []) ()
        in
        let _ = expect "the run token lives" 201 r in
        let* r =
          as_m `PATCH "/api/v1/agents/own"
            ~body:(`Assoc [ ("description", `String "mine") ])
            ()
        in
        let _ = expect "its own" 200 r in
        let* r = as_m `DELETE "/api/v1/agents/free" () in
        let _ = expect "without access" 204 r in
        ignore m;
        Lwt.return_unit);
    test "a no-access member takes in only the agents of its vaults" (fun env ->
        let* _, token, password =
          add_user env ~email:"n@example.com" No_access
        in
        let as_owner meth target ?body () =
          call_json env meth target ?body ()
        in
        let as_n meth target ?body () =
          call_json env ~auth:(Token token) meth target ?body ()
        in
        let* () =
          Lwt_list.iter_s
            (fun v ->
              let* r =
                as_owner `POST "/api/v1/vaults"
                  ~body:(`Assoc [ ("name", `String v) ])
                  ()
              in
              let _ = expect ("vault " ^ v) 201 r in
              let* r =
                as_owner `PUT
                  (Printf.sprintf "/api/v1/vaults/%s/members/n@example.com" v)
                  ~body:(`Assoc [ ("role", `String "member") ])
                  ()
              in
              let _ = expect ("n in " ^ v) 200 r in
              Lwt.return_unit)
            [ "one"; "two" ]
        in
        let* () =
          Lwt_list.iter_s
            (fun a ->
              let* r =
                as_owner `POST "/api/v1/agents"
                  ~body:(`Assoc [ ("name", `String a) ])
                  ()
              in
              let _ = expect ("agent " ^ a) 201 r in
              Lwt.return_unit)
            [ "free"; "mover" ]
        in
        let* r = as_owner `PUT "/api/v1/agents/mover/vaults/one" () in
        let _ = expect "mover in one" 204 r in
        (* An agent left without access is not the no-access user's. *)
        let* r = as_n `PUT "/api/v1/agents/free/vaults/one" () in
        let _ = expect "free refused" 403 r in
        (* An agent of its own vaults goes to another of them. *)
        let* r = as_n `PUT "/api/v1/agents/mover/vaults/two" () in
        let _ = expect "mover to two" 204 r in
        let* session, csrf =
          let+ p =
            ui env `POST "/login"
              ~form:[ ("email", "n@example.com"); ("password", password) ]
              ()
          in
          let s = Option.get p.cookie in
          (s, Ui.csrf_of_token s)
        in
        let* p = ui env ~session `GET "/vaults/one/agents" () in
        Alcotest.(check bool)
          "not offered" false
          (contains p.text "value=\"free\"");
        let* p =
          ui env ~session ~csrf `POST "/vaults/one/agents"
            ~form:[ ("agent", "free") ]
            ()
        in
        Alcotest.(check int) "the UI refuses too" 403 p.status;
        let+ r = as_owner `GET "/api/v1/agents/free/vaults" () in
        Alcotest.(check int)
          "free still without access" 0
          (List.length (items (expect "free's vaults" 200 r))));
    test "a vault's members and proxies make and revoke sessions" (fun env ->
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let* _ =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let* _ = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let* p, proxy, _ = add_user env ~email:"p@example.com" No_access in
        let* _, other, _ = add_user env ~email:"o@example.com" No_access in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/members/p@example.com"
            ~body:(`Assoc [ ("role", `String "proxy") ])
            ()
        in
        let _ = expect "add a proxy" 200 r in
        let target =
          `Assoc [ ("agent", `String "bot"); ("vault", `String "main") ]
        in
        let* r =
          call_json env ~auth:(Token other) `POST "/api/v1/sessions"
            ~body:target ()
        in
        let _ = expect "not a member" 422 r in
        let* r =
          call_json env ~auth:(Token proxy) `POST "/api/v1/sessions"
            ~body:target ()
        in
        let mine = expect "a proxy's session" 201 r in
        let* r = call_json env `POST "/api/v1/sessions" ~body:target () in
        let admins = expect "an admin's session" 201 r in
        let* r =
          call_json env ~auth:(Token proxy) `POST "/api/v1/run-tokens"
            ~body:
              (`Assoc
                 [
                   ("name", `String "ci");
                   ("agent", `String "bot");
                   ("vault", `String "main");
                 ])
            ()
        in
        let run = expect "a proxy's run token" 201 r in
        let* r = call_json env ~auth:(Token proxy) `GET "/api/v1/sessions" () in
        Alcotest.(check int)
          "sees both" 2
          (List.length (items (expect "list" 200 r)));
        let* r = call_json env ~auth:(Token other) `GET "/api/v1/sessions" () in
        Alcotest.(check int)
          "sees none" 0
          (List.length (items (expect "list" 200 r)));
        let id j = to_string (member "id" j) in
        let* r =
          call_json env ~auth:(Token proxy) `DELETE
            ("/api/v1/sessions/" ^ id admins)
            ()
        in
        let _ = expect "not another's" 403 r in
        let* r =
          call_json env ~auth:(Token other) `DELETE
            ("/api/v1/sessions/" ^ id admins)
            ()
        in
        let _ = expect "not outside" 404 r in
        (* Removing the proxy revokes what it made there, and only that. *)
        let* r =
          call_json env `DELETE ("/api/v1/vaults/main/members/" ^ p.id) ()
        in
        let _ = expect "remove" 204 r in
        let alive token =
          let+ status, _ =
            call_json env ~auth:(Token token) `GET "/api/v1/session" ()
          in
          status = 200
        in
        let* a = alive (to_string (member "token" mine)) in
        Alcotest.(check bool) "the proxy's session ends" false a;
        let* a = alive (to_string (member "token" admins)) in
        Alcotest.(check bool) "the admin's lives" true a;
        let* r =
          call_json env
            ~auth:(Token (to_string (member "token" run)))
            `POST "/api/v1/sessions" ~body:(`Assoc []) ()
        in
        let _ = expect "the run token is gone" 401 r in
        Lwt.return_unit);
    test "deleting a user revokes what it made" (fun env ->
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let* _ =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let* _ = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let* u, token, _ = add_user env ~email:"m@example.com" Member in
        let* _ =
          call_json env `PUT "/api/v1/vaults/main/members/m@example.com"
            ~body:(`Assoc [ ("role", `String "member") ])
            ()
        in
        let* r =
          call_json env ~auth:(Token token) `POST "/api/v1/sessions"
            ~body:
              (`Assoc [ ("agent", `String "bot"); ("vault", `String "main") ])
            ()
        in
        let session = to_string (member "token" (expect "session" 201 r)) in
        let* r = call_json env `DELETE ("/api/v1/users/" ^ u.id) () in
        let _ = expect "delete" 204 r in
        let* r =
          call_json env ~auth:(Token session) `GET "/api/v1/session" ()
        in
        let _ = expect "ended" 401 r in
        Lwt.return_unit);
    test "the UI asks an owner to join, and hides what a role cannot do"
      (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let* _, _, carol_password =
          add_user env ~email:"carol@example.com" Owner
        in
        let* _, _, proxy_password =
          add_user env ~email:"p@example.com" No_access
        in
        let* _ =
          call_json env `PUT "/api/v1/vaults/main/members/p@example.com"
            ~body:(`Assoc [ ("role", `String "proxy") ])
            ()
        in
        let login email password =
          let+ p =
            ui env `POST "/login"
              ~form:[ ("email", email); ("password", password) ]
              ()
          in
          let s = Option.get p.cookie in
          (s, Ui.csrf_of_token s)
        in
        let* carol, carol_csrf = login "carol@example.com" carol_password in
        let* p = ui env ~session:carol `GET "/vaults" () in
        check_contains "not joined" p.text "Not joined";
        let* p = ui env ~session:carol `GET "/vaults/main/services" () in
        Alcotest.(check int) "join page" 403 p.status;
        check_contains "join" p.text "Join as an admin";
        let* p =
          ui env ~session:carol ~csrf:carol_csrf `POST "/vaults/main/members"
            ~form:[ ("email", "carol@example.com"); ("role", "admin") ]
            ()
        in
        Alcotest.(check (option string))
          "joined" (Some "/vaults/main/services") p.location;
        let* p = ui env ~session:carol `GET "/vaults/main/services" () in
        Alcotest.(check int) "inside" 200 p.status;
        check_contains "add" p.text "/vaults/main/services/new";
        let* p = ui env ~session:carol `GET "/vaults/main/members" () in
        check_contains "members" p.text "p@example.com";
        check_contains "add member" p.text {|name="role"|};
        let* proxy, _ = login "p@example.com" proxy_password in
        let* p = ui env ~session:proxy `GET "/vaults/main/services" () in
        Alcotest.(check int) "a proxy sees" 200 p.status;
        Alcotest.(check bool)
          "no add" false
          (contains p.text "/vaults/main/services/new");
        Alcotest.(check bool)
          "no settings" false
          (contains p.text "/vaults/main/settings");
        let* p = ui env ~session:proxy `GET "/vaults/main/members" () in
        Alcotest.(check bool)
          "no member form" false
          (contains p.text {|name="role"|});
        let* p = ui env ~session:proxy `GET "/vaults/main/settings" () in
        Alcotest.(check int) "settings refused" 403 p.status;
        check_contains "why" p.text "Your role on this vault";
        Lwt.return_unit);
    test "taking the owner role away asks first" (fun env ->
        let* _ = add_user env ~email:"carol@example.com" Owner in
        let* _ = add_user env ~email:"member@example.com" Member in
        let* session, _ = log_in env in
        let+ p = ui env ~session `GET "/users" () in
        check_contains "another owner" p.text
          {|hx-confirm="Take the owner role from carol@example.com?|};
        check_contains "oneself" p.text {|hx-confirm="Give up the owner role?|};
        Alcotest.(check bool)
          "not for a member" false
          (contains p.text "Take the owner role from member@example.com"));
    test "giving up the admin role on a vault asks first" (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "vault" 201 r in
        let* _, _, password = add_user env ~email:"a@example.com" Member in
        let* _ = add_user env ~email:"b@example.com" Member in
        let* () =
          Lwt_list.iter_s
            (fun e ->
              let+ r =
                call_json env `PUT
                  ("/api/v1/vaults/main/members/" ^ e)
                  ~body:(`Assoc [ ("role", `String "admin") ])
                  ()
              in
              ignore (expect e 200 r))
            [ "a@example.com"; "b@example.com" ]
        in
        let* p =
          ui env `POST "/login"
            ~form:[ ("email", "a@example.com"); ("password", password) ]
            ()
        in
        let+ p =
          ui env ~session:(Option.get p.cookie) `GET "/vaults/main/members" ()
        in
        let confirm = {|hx-confirm="Give up the admin role on this vault?|} in
        let rec count i =
          if
            not
              (contains
                 (String.sub p.text i (String.length p.text - i))
                 confirm)
          then 0
          else 1 + count (find_from p.text i confirm + 1)
        in
        (* Once for each lower role, on the own row only. *)
        Alcotest.(check int) "own row" 2 (count 0));
    test "an owner changes roles in the UI" (fun env ->
        let* u, _, _ = add_user env ~email:"member@example.com" Member in
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* p =
          post "/users"
            [
              ("email", "new@example.com");
              ("password", "a long password 1");
              ("instance_role", "no-access");
            ]
        in
        Alcotest.(check int) "created" 303 p.status;
        let* n =
          Store.find_user_by_email env.store "new@example.com"
          |> Lwt.map (fun r -> Option.get (Result.get_ok r))
        in
        Alcotest.(check bool) "no access" true (n.instance_role = Role.No_access);
        let* p =
          post ("/users/" ^ u.id ^ "/role") [ ("instance_role", "owner") ]
        in
        Alcotest.(check int) "changed" 303 p.status;
        let* got = Store.get_user env.store u.id |> Lwt.map Result.get_ok in
        Alcotest.(check bool) "owner" true (got.instance_role = Role.Owner);
        let* owner = owner_id env in
        (* With another owner, one can give up the role, and leaves the page. *)
        let* p =
          post ("/users/" ^ owner ^ "/role") [ ("instance_role", "member") ]
        in
        Alcotest.(check (option string)) "away" (Some "/vaults") p.location;
        let* p =
          post ("/users/" ^ u.id ^ "/role") [ ("instance_role", "member") ]
        in
        Alcotest.(check int) "now refused" 403 p.status;
        Lwt.return_unit);
  ]

(* The record of administrative changes *)

let latest_event env =
  let+ r =
    Store.list_audit env.store { Store.audit_filter with audit_limit = 1 }
  in
  match r with
  | Ok (e :: _) -> Some e
  | Ok [] -> None
  | Error e -> Alcotest.fail (Store.error_message e)

(* An OAuth slot, as an agent sends it, for the fake token endpoint. *)
let oauth_slot ?(key = "DRIVE_TOKEN") ?(token_auth = "post")
    ?(authorize_url = "https://idp.example/authorize?access_type=offline")
    ?token_url env =
  `Assoc
    [
      ("key", `String key);
      ("description", `String "Your Drive token");
      ( "oauth",
        `Assoc
          [
            ("authorize_url", `String authorize_url);
            ( "token_url",
              `String (Option.value token_url ~default:env.endpoint.url) );
            ("client_id", `String "client-1");
            ("token_auth", `String token_auth);
            ("scopes", `List [ `String "drive"; `String "openid" ]);
          ] );
    ]

(* Runs [f], and gives what it logged too. *)
let logged f =
  let buf = Buffer.create 256 in
  let reporter =
    {
      Logs.report =
        (fun src level ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf
                (fun line ->
                  Buffer.add_string buf
                    (Printf.sprintf "%s %s %s\n" (Logs.Src.name src)
                       (Logs.level_to_string (Some level))
                       line);
                  over ();
                  k ())
                fmt));
    }
  in
  (* Dream sets its reporter at its first log, unless it already has: set it
     now, so that ours stays. *)
  Dream.initialize_log ();
  let old_reporter = Logs.reporter () and old_level = Logs.level () in
  Logs.set_reporter reporter;
  Logs.set_level (Some Logs.Info);
  let+ x =
    Lwt.finalize f (fun () ->
        Logs.set_reporter old_reporter;
        Logs.set_level old_level;
        Lwt.return_unit)
  in
  (x, Buffer.contents buf)

(* The steps of approving a proposal with an OAuth slot in the UI session
   [session]: the approve button (confirmed with the password), the provider,
   its callback and the page's button. *)
type oauth_approval = {
  to_provider : page;  (** What the approve button answered. *)
  location : Uri.t option;
  callback : page option;
  finish : page option;
}

let approve_oauth ?(vault = "main") ?(form = []) ?(provider_code = true)
    ?(finish = true) env ~session ~csrf id =
  let* v = Lwt.map Result.get_ok (Store.get_vault env.store vault) in
  let* view =
    Lwt.map Result.get_ok
      (Store.view_proposal env.store ~vault_id:v.id id ~now:(Ptime_clock.now ()))
  in
  let* p =
    ui env ~session ~csrf `POST
      (Printf.sprintf "/vaults/%s/proposals/%s/approve" vault id)
      ~form:(("version", view.version) :: form)
      ()
  in
  if p.status <> 303 then
    Lwt.return
      { to_provider = p; location = None; callback = None; finish = None }
  else
    let u = Uri.of_string (Option.get p.location) in
    let q k = Option.get (Uri.get_query_param u k) in
    if provider_code then
      env.endpoint.code <- Some ("code-1", q "code_challenge");
    (* The provider sends the browser back, without the Strict session
       cookie, and without any cookie of keystile's. *)
    let* back =
      ui env `GET
        ("/oauth/callback?"
        ^ Uri.encoded_of_query
            (if provider_code then
               [ ("code", [ "code-1" ]); ("state", [ q "state" ]) ]
             else [ ("error", [ "access_denied" ]); ("state", [ q "state" ]) ])
        )
        ()
    in
    let key =
      let prefix = "name=\"approval\" value=\"" in
      match String.split_on_char '\n' back.text with
      | _ when not (contains back.text prefix) -> None
      | _ ->
          let i = find_from back.text 0 prefix + String.length prefix in
          Some (String.sub back.text i (String.index_from back.text i '"' - i))
    in
    let* done_ =
      match key with
      | Some key when finish ->
          let+ f =
            ui env ~session ~csrf `POST
              (Printf.sprintf "/vaults/%s/proposals/%s/connected" vault id)
              ~form:[ ("approval", key) ]
              ()
          in
          Some f
      | _ -> Lwt.return None
    in
    Lwt.return
      {
        to_provider = p;
        location = Some u;
        callback = Some back;
        finish = done_;
      }

(* Runs [f], a call of route [route] that changes something, and checks that
   it recorded the change as [kind] ("user" or "agent"). *)
let recorded env covered ~kind route f =
  let* before = latest_event env in
  let* x = f () in
  let+ after = latest_event env in
  let id = function Some (e : Store.audit_event) -> e.event_id | None -> 0 in
  let what = fst route ^ " " ^ snd route in
  if id after <= id before then Alcotest.failf "%s: nothing recorded" what;
  Alcotest.(check string)
    (what ^ ": actor") kind (Option.get after).actor.actor_kind;
  covered := route :: !covered;
  x

(* The answer of [call] when the token or the UI session of its request has
   expired by the time of the save, checked to have recorded nothing. [call]
   gets the API to call for each request. *)
let expires_meanwhile env what call =
  let now = Ptime_clock.now () in
  let hours n =
    Option.get (Ptime.add_span now (Ptime.Span.of_int_s (n * 3600)))
  in
  let text = Ptime.to_rfc3339 ~tz_offset_s:0 ~frac_s:6 (hours 1) in
  let* r =
    Store.in_transaction env.store (fun (module C : Caqti_lwt.CONNECTION) ->
        Lwt_list.fold_left_s
          (fun r table ->
            match r with
            | Error _ -> Lwt.return r
            | Ok () ->
                C.exec
                  Caqti_request.Infix.(
                    (Caqti_type.string ->. Caqti_type.unit)
                      ("UPDATE " ^ table ^ " SET expires_at = ?"))
                  text)
          (Ok ())
          [ "api_tokens"; "ui_sessions"; "run_tokens"; "sessions" ])
  in
  Result.iter_error (fun e -> Alcotest.fail (Store.error_message e)) r;
  let api_of (api : Api.t) =
    let let_in = ref false in
    let clock () =
      if !let_in then hours 2
      else (
        let_in := true;
        now)
    in
    { api with now = clock }
  in
  let* before = latest_event env in
  let refresh_token = env.endpoint.refresh_token in
  let* x = call api_of in
  env.endpoint.refresh_token <- refresh_token;
  let+ after = latest_event env in
  let id = Option.map (fun (e : Store.audit_event) -> e.event_id) in
  Alcotest.(check (option int))
    (what ^ ": nothing written")
    (id before) (id after);
  x

let writes routes =
  List.filter_map
    (fun (m, path, _) -> if m = "GET" then None else Some (m, path))
    routes
  |> List.sort_uniq compare

(* Values that must not be recorded, nor shown by the record's routes. *)
let marker = "MARKER-VALUE-7f3a"

let audit_tests =
  [
    test "an owner who has not joined sees only who changed what in a vault"
      (fun env ->
        let ok what status r = ignore (expect what status r) in
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        ok "vault" 201 r;
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/GITHUB_TOKEN"
            ~body:(`Assoc [ ("value", `String marker) ])
            ()
        in
        ok "credential" 204 r;
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:bearer_service ()
        in
        ok "service" 201 r;
        (* An OAuth credential, and a refresh of it by the proxy. *)
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/OAUTH_TOKEN"
            ~body:
              (`Assoc
                 [
                   ( "oauth",
                     `Assoc
                       [
                         ("token_url", `String env.endpoint.url);
                         ("client_id", `String "oauth-client-1");
                         ("refresh_token", `String "refresh-0");
                       ] );
                 ])
            ()
        in
        ok "oauth credential" 204 r;
        let* () =
          let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
          let* r =
            Lwt.map
              (fun r -> Option.get (Result.get_ok r))
              (Store.get_oauth_refresh env.store ~vault_id:v.id
                 ~key:"OAUTH_TOKEN")
          in
          Lwt.map
            (fun r -> ignore (Result.get_ok r))
            (Store.finish_refresh env.store ~credential_id:r.credential_id
               ~generation:r.generation ~ciphertext:"sealed" ~refresh_token:None
               ~expires_at:None ~now:(Ptime_clock.now ()))
        in
        let* _, carol, password =
          add_user env ~email:"carol@example.com" Owner
        in
        let as_carol = call_json env ~auth:(Token carol) in
        let row j action =
          List.find (fun e -> to_string (member "action" e) = action) (items j)
        in
        let* r = as_carol `GET "/api/v1/audit" () in
        let j = expect "audit" 200 r in
        List.iter
          (fun (action, kind) ->
            let e = row j action in
            Alcotest.(check string)
              (action ^ ": vault") "main"
              (to_string (member "name" (member "vault" e)));
            Alcotest.(check string)
              (action ^ ": kind") kind
              (to_string (member "kind" (member "target" e)));
            Alcotest.(check (list string))
              (action ^ ": hidden") [ "null"; "null"; "null" ]
              (List.map Yojson.Safe.to_string
                 [
                   member "id" (member "target" e);
                   member "name" (member "target" e);
                   member "changes" e;
                 ]))
          [
            ("credential.set", "credential");
            ("credential.refresh", "credential");
            ("service.create", "service");
          ];
        Alcotest.(check int)
          "every credential row is hidden" 0
          (List.length
             (List.filter
                (fun e ->
                  String.starts_with ~prefix:"credential."
                    (to_string (member "action" e))
                  && member "changes" e <> `Null)
                (items j)));
        Alcotest.(check string)
          "the vault's own row" "main"
          (to_string (member "name" (member "target" (row j "vault.create"))));
        let text = Yojson.Safe.to_string j in
        List.iter
          (fun v ->
            if contains text v then Alcotest.failf "%s in the owner's /audit" v)
          [
            "GITHUB_TOKEN";
            "api.github.com";
            "github";
            "OAUTH_TOKEN";
            "oauth-client-1";
          ];
        let* r = as_carol `GET "/api/v1/audit?target=GITHUB_TOKEN" () in
        Alcotest.(check int)
          "the filter does not find it" 0
          (List.length (items (expect "filter" 200 r)));
        let* p =
          ui env `POST "/login"
            ~form:[ ("email", "carol@example.com"); ("password", password) ]
            ()
        in
        let session = Option.get p.cookie in
        let* p = ui env ~session `GET "/audit" () in
        check_contains "the action" p.text "credential.set";
        List.iter
          (fun v ->
            if contains p.text v then Alcotest.failf "%s on the /audit page" v)
          [ "GITHUB_TOKEN"; "api.github.com" ];
        let* p = ui env ~session `GET "/audit?target=GITHUB_TOKEN" () in
        Alcotest.(check bool)
          "the page's filter does not find it" false
          (contains p.text "credential.set");
        (* Once carol joins, she sees all of it. *)
        let* r =
          as_carol `PUT "/api/v1/vaults/main/members/carol@example.com"
            ~body:(`Assoc [ ("role", `String "admin") ])
            ()
        in
        ok "join" 200 r;
        let* r = as_carol `GET "/api/v1/audit?target=GITHUB_TOKEN" () in
        Alcotest.(check (list string))
          "found after joining" [ "credential.set" ]
          (List.map
             (fun e -> to_string (member "action" e))
             (items (expect "joined" 200 r)));
        let+ p = ui env ~session `GET "/audit" () in
        check_contains "shown after joining" p.text "GITHUB_TOKEN");
    test "the pages leave out the refreshes unless asked, the API on asking"
      (fun env ->
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        ignore (expect "vault" 201 r);
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let get what r =
          match r with Ok x -> x | Error _ -> Alcotest.failf "%s failed" what
        in
        let* r =
          Store.set_oauth_credential env.store ~vault_id:v.id ~key:"OAUTH_TOKEN"
            ~ciphertext:"access-0"
            ~client:
              {
                token_url = "https://auth.example.com/token";
                client_id = "client-1";
                token_auth = `Basic;
                scopes = None;
              }
            ~secrets:{ client_secret = None; refresh_token = "refresh-0" }
            ~expires_at:None
        in
        get "oauth" r;
        let state () =
          let+ r =
            Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"OAUTH_TOKEN"
          in
          Option.get (get "state" r)
        in
        let now = Ptime_clock.now () in
        let* (s : Store.oauth_refresh) = state () in
        let* r =
          Store.finish_refresh env.store ~credential_id:s.credential_id
            ~generation:s.generation ~ciphertext:"access-1" ~refresh_token:None
            ~expires_at:None ~now
        in
        ignore (get "finish" r);
        let* (s : Store.oauth_refresh) = state () in
        let* r =
          Store.fail_refresh env.store ~credential_id:s.credential_id
            ~generation:s.generation ~error:"invalid_grant" ~stop:true
            ~retry_at:None ~now
        in
        ignore (get "stop" r);
        let refresh = "credential.refresh</span>" in
        let stop = "credential.refresh_stop</span>" in
        let* p =
          ui env `POST "/login"
            ~form:
              [ ("email", "owner@example.com"); ("password", owner_password) ]
            ()
        in
        let session = Option.get p.cookie in
        let* () =
          Lwt_list.iter_s
            (fun path ->
              let* p = ui env ~session `GET path () in
              Alcotest.(check bool)
                (path ^ ": no refresh") false (contains p.text refresh);
              check_contains (path ^ ": the stop") p.text stop;
              check_contains (path ^ ": the box") p.text
                "Show automatic refreshes";
              let* p = ui env ~session `GET (path ^ "?refresh=on") () in
              check_contains (path ^ ": checked, the refresh") p.text refresh;
              check_contains (path ^ ": checked, the stop") p.text stop;
              let+ p =
                ui env ~session `GET (path ^ "?action=credential.refresh") ()
              in
              check_contains (path ^ ": asked by name") p.text refresh)
            [ "/audit"; "/vaults/main/activity" ]
        in
        let actions path =
          let+ r = call_json env `GET path () in
          List.map
            (fun e -> to_string (member "action" e))
            (items (expect path 200 r))
        in
        let has a l = List.mem a l in
        let* all = actions "/api/v1/audit" in
        let* hidden = actions "/api/v1/audit?hide_refresh=true" in
        let* vault_hidden =
          actions "/api/v1/vaults/main/audit?hide_refresh=true"
        in
        Alcotest.(check (list bool))
          "the API"
          [ true; true; false; true; false; true ]
          [
            has "credential.refresh" all;
            has "credential.refresh_stop" all;
            has "credential.refresh" hidden;
            has "credential.refresh_stop" hidden;
            has "credential.refresh" vault_hidden;
            has "credential.refresh_stop" vault_hidden;
          ];
        let+ r = call_json env `GET "/api/v1/audit?hide_refresh=yes" () in
        ignore (expect "a bad value" 400 r));
    test "deleting a user or an agent shows in the vault's activity" (fun env ->
        let ok what status r = ignore (expect what status r) in
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        ok "vault" 201 r;
        let* m, _, _ = add_user env ~email:"m@example.com" Member in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/members/m@example.com"
            ~body:(`Assoc [ ("role", `String "member") ])
            ()
        in
        ok "member" 200 r;
        let* r =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        ok "agent" 201 r;
        let* r = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        ok "grant" 204 r;
        let* r = call_json env `DELETE ("/api/v1/users/" ^ m.id) () in
        ok "delete user" 204 r;
        let* r = call_json env `DELETE "/api/v1/agents/bot" () in
        ok "delete agent" 204 r;
        let+ r = call_json env `GET "/api/v1/vaults/main/audit" () in
        let rows =
          List.map
            (fun e ->
              ( to_string (member "action" e),
                Yojson.Safe.to_string (member "changes" e) ))
            (items (expect "activity" 200 r))
        in
        List.iter
          (fun row ->
            if not (List.mem row rows) then
              Alcotest.failf "no %s %s in the activity" (fst row) (snd row))
          [
            ("member.remove", {|{"role":"member","reason":"user.delete"}|});
            ("agent.revoke", {|{"reason":"agent.delete"}|});
          ]);
    test "a change is one line of the log, and its names are recorded as given"
      (fun env ->
        let email = "ann\nlee@example.com" and name = "ci\nthe 鍵\194\155" in
        let logged_change what request =
          let* r, log = logged request in
          ignore (expect what 201 r);
          let+ e = latest_event env in
          (Option.get e, log)
        in
        let* e, log =
          logged_change "user" (fun () ->
              call_json env `POST "/api/v1/users"
                ~body:
                  (`Assoc
                     [
                       ("email", `String email);
                       ("password", `String "a long password 1");
                     ])
                ())
        in
        check_contains "the target" log
          "user.create by user owner@example.com (api_token) on user \
           ann%0Alee@example.com\n";
        Alcotest.(check (option string))
          "recorded" (Some email) e.event_target_name;
        let+ e, log =
          logged_change "token" (fun () ->
              call_json env
                ~auth:(Basic (email, "a long password 1"))
                `POST "/api/v1/tokens"
                ~body:(`Assoc [ ("name", `String name) ])
                ())
        in
        check_contains "the actor and the target" log
          "token.create by user ann%0Alee@example.com (password) on api_token \
           ci%0Athe 鍵%C2%9B\n";
        Alcotest.(check string) "the actor recorded" email e.actor.actor_label;
        Alcotest.(check (option string))
          "the name recorded" (Some name) e.event_target_name);
    test "saving a setting unchanged records nothing" (fun env ->
        let count () =
          let+ r =
            Store.list_audit env.store
              { Store.audit_filter with audit_action = Some "settings.update" }
          in
          List.length (Result.get_ok r)
        in
        let patch () =
          let+ r =
            call_json env `PATCH "/api/v1/settings"
              ~body:(`Assoc [ ("audit_retention_days", `Int 90) ])
              ()
          in
          ignore (expect "settings" 200 r)
        in
        let* () = patch () in
        let* once = count () in
        let* () = patch () in
        let* again = count () in
        Alcotest.(check int) "API" once again;
        let* session, csrf = log_in env in
        let post () =
          let+ p =
            ui env ~session ~csrf `POST "/settings/logs"
              ~form:
                [
                  ("log_retention_days", "3"); ("log_max_rows_per_vault", "10");
                ]
              ()
          in
          Alcotest.(check int) "saved" 200 p.status
        in
        let* () = post () in
        let* once = count () in
        let* () = post () in
        let* again = count () in
        Alcotest.(check int) "UI" once again;
        (* The log-in names the user by its email. *)
        let+ r =
          Store.list_audit env.store
            { Store.audit_filter with audit_action = Some "user.log_in" }
        in
        Alcotest.(check (list (option string)))
          "log-in target"
          [ Some "owner@example.com" ]
          (List.map
             (fun (e : Store.audit_event) -> e.event_target_name)
             (Result.get_ok r)));
    test
      "every write of the API needs its token, and is recorded without values"
      (fun env ->
        let covered = ref [] in
        let call_r ?(auth = Token env.token) ?(kind = "user") ?(api = env.api)
            route target ?body status =
          let what = fst route ^ " " ^ target in
          let call api =
            call_json { env with api } ~auth
              (meth_of (fst route))
              target ?body ()
          in
          let* r =
            expires_meanwhile env what (fun api_of -> call (api_of api))
          in
          let _ = expect (what ^ ", expired") 401 r in
          recorded env covered ~kind route (fun () ->
              let+ r = call api in
              expect what status r)
        in
        let* owner = owner_id env in
        let* _ =
          call_r ("POST", "/api/v1/vaults") "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            201
        in
        let* _ =
          call_r
            ("PATCH", "/api/v1/vaults/{vault}")
            "/api/v1/vaults/main"
            ~body:(`Assoc [ ("unmatched_host_policy", `String "passthrough") ])
            200
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/vaults/{vault}/credentials/{key}")
            "/api/v1/vaults/main/credentials/GITHUB_TOKEN"
            ~body:(`Assoc [ ("value", `String marker) ])
            204
        in
        (* An OAuth credential, then a value in its place. *)
        let* _ =
          call_r
            ("PUT", "/api/v1/vaults/{vault}/credentials/{key}")
            "/api/v1/vaults/main/credentials/OAUTH_TOKEN"
            ~body:
              (`Assoc
                 [
                   ( "oauth",
                     `Assoc
                       [
                         ("token_url", `String env.endpoint.url);
                         ("client_id", `String "client-1");
                         ("token_auth", `String "post");
                         ("client_secret", `String (marker ^ " secret"));
                         ("refresh_token", `String "refresh-0");
                       ] );
                 ])
            204
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/vaults/{vault}/credentials/{key}")
            "/api/v1/vaults/main/credentials/OAUTH_TOKEN"
            ~body:(`Assoc [ ("value", `String marker) ])
            204
        in
        let* _ =
          call_r
            ("POST", "/api/v1/vaults/{vault}/services")
            "/api/v1/vaults/main/services" ~body:bearer_service 201
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/vaults/{vault}/services/{service}")
            "/api/v1/vaults/main/services/github" ~body:bearer_service 200
        in
        let* j =
          call_r ("POST", "/api/v1/users") "/api/v1/users"
            ~body:
              (`Assoc
                 [
                   ("email", `String "two@example.com");
                   ("password", `String (marker ^ " password"));
                   ("instance_role", `String "member");
                 ])
            201
        in
        let two = to_string (member "id" j) in
        let* _ =
          call_r
            ("PATCH", "/api/v1/users/{id}")
            ("/api/v1/users/" ^ two)
            ~body:(`Assoc [ ("instance_role", `String "no-access") ])
            200
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/vaults/{vault}/members/{user}")
            "/api/v1/vaults/main/members/two@example.com"
            ~body:(`Assoc [ ("role", `String "proxy") ])
            200
        in
        let* _ =
          call_r
            ("DELETE", "/api/v1/vaults/{vault}/members/{user}")
            "/api/v1/vaults/main/members/two@example.com" 204
        in
        let identity user_id subject =
          Lwt.map
            (fun r -> (Result.get_ok r : Store.identity).id)
            (Store.link_identity env.store ~user_id ~issuer:"https://idp.test"
               ~subject ~email:None)
        in
        let* theirs = identity two "two" in
        let* _ =
          call_r
            ("DELETE", "/api/v1/users/{id}/identities/{identity}")
            (Printf.sprintf "/api/v1/users/%s/identities/%s" two theirs)
            204
        in
        let* mine = identity owner "owner" in
        let* _ =
          call_r
            ("DELETE", "/api/v1/me/identities/{id}")
            ("/api/v1/me/identities/" ^ mine)
            204
        in
        let* () =
          with_idp env (fun _ api ->
              let* j =
                call_r ~api
                  ("POST", "/api/v1/users/{id}/link-urls")
                  (Printf.sprintf "/api/v1/users/%s/link-urls" two)
                  201
              in
              let+ _ =
                call_r
                  ("DELETE", "/api/v1/link-urls/{id}")
                  ("/api/v1/link-urls/" ^ to_string (member "id" j))
                  204
              in
              ())
        in
        let* _ =
          call_r ("DELETE", "/api/v1/users/{id}") ("/api/v1/users/" ^ two) 204
        in
        let* _ =
          call_r ("POST", "/api/v1/agents") "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            201
        in
        let* _ =
          call_r
            ("PATCH", "/api/v1/agents/{agent}")
            "/api/v1/agents/bot"
            ~body:(`Assoc [ ("description", `String "a bot") ])
            200
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/agents/{agent}/vaults/{vault}")
            "/api/v1/agents/bot/vaults/main" 204
        in
        let agent_vault =
          [ ("agent", `String "bot"); ("vault", `String "main") ]
        in
        let* j =
          call_r
            ("POST", "/api/v1/run-tokens")
            "/api/v1/run-tokens"
            ~body:(`Assoc (("name", `String "ci") :: agent_vault))
            201
        in
        let run = to_string (member "token" j)
        and run_id = to_string (member "id" j) in
        let* j =
          call_r
            ("POST", "/api/v1/agents/{agent}/tokens")
            "/api/v1/agents/bot/tokens"
            ~body:(`Assoc [ ("name", `String "prod") ])
            201
        in
        let* _ =
          call_r
            ("DELETE", "/api/v1/agents/{agent}/tokens/{id}")
            ("/api/v1/agents/bot/tokens/" ^ to_string (member "id" j))
            204
        in
        let* j =
          call_r ~auth:(Token run) ~kind:"agent"
            ("POST", "/api/v1/sessions")
            "/api/v1/sessions" ~body:(`Assoc agent_vault) 201
        in
        let session = to_string (member "token" j) in
        let* _ =
          call_r ~auth:(Token session) ~kind:"agent"
            ("POST", "/api/v1/session/proposals")
            "/api/v1/session/proposals"
            ~body:
              (`Assoc
                 [
                   ( "credentials",
                     `List
                       [
                         `Assoc
                           [
                             ("key", `String "NEW_KEY");
                             ("description", `String "a key");
                           ];
                       ] );
                 ])
            201
        in
        let* _ =
          call_r ~auth:(Token run) ~kind:"agent"
            ("DELETE", "/api/v1/sessions/{id}")
            ("/api/v1/sessions/" ^ to_string (member "id" j))
            204
        in
        let* _ =
          call_r
            ("DELETE", "/api/v1/run-tokens/{id}")
            ("/api/v1/run-tokens/" ^ run_id)
            204
        in
        let* _ =
          call_r
            ("DELETE", "/api/v1/agents/{agent}/vaults/{vault}")
            "/api/v1/agents/bot/vaults/main" 204
        in
        let* _ =
          call_r ("DELETE", "/api/v1/agents/{agent}") "/api/v1/agents/bot" 204
        in
        let* _ =
          call_r
            ("DELETE", "/api/v1/vaults/{vault}/services/{service}")
            "/api/v1/vaults/main/services/github" 204
        in
        let* _ =
          call_r
            ("DELETE", "/api/v1/vaults/{vault}/credentials/{key}")
            "/api/v1/vaults/main/credentials/GITHUB_TOKEN" 204
        in
        let* j =
          call_r ("POST", "/api/v1/tokens") "/api/v1/tokens"
            ~body:(`Assoc [ ("name", `String "second") ])
            201
        in
        let api_token = to_string (member "token" j) in
        let* _ =
          call_r
            ("DELETE", "/api/v1/tokens/{id}")
            ("/api/v1/tokens/" ^ to_string (member "id" j))
            204
        in
        let* _ =
          call_r
            ("PATCH", "/api/v1/settings")
            "/api/v1/settings"
            ~body:(`Assoc [ ("audit_retention_days", `Int 400) ])
            200
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/master-password")
            "/api/v1/master-password"
            ~body:
              (`Assoc
                 [
                   ("current", `String master);
                   ("new", `String (marker ^ " master"));
                 ])
            204
        in
        let* _ =
          call_r
            ("PUT", "/api/v1/me/password")
            "/api/v1/me/password"
            ~body:
              (`Assoc
                 [
                   ("current", `String owner_password);
                   ("new", `String (marker ^ " owner"));
                 ])
            204
        in
        (* A vault's admins read its part. *)
        let* r = call_json env `GET "/api/v1/vaults/main/audit?limit=1000" () in
        let vault_part = expect "vault audit" 200 r in
        Alcotest.(check bool)
          "only the vault" true
          (List.for_all
             (fun e -> to_string (member "name" (member "vault" e)) = "main")
             (items vault_part));
        let* _ =
          call_r ("DELETE", "/api/v1/vaults/{vault}") "/api/v1/vaults/main" 204
        in
        Alcotest.(check (list (pair string string)))
          "every write route"
          (writes expected_api_routes)
          (List.sort_uniq compare !covered);
        let* r = call_json env `GET "/api/v1/audit?limit=1000" () in
        let all = expect "audit" 200 r in
        let text =
          Yojson.Safe.to_string all ^ Yojson.Safe.to_string vault_part
        in
        List.iter
          (fun v ->
            if contains text v then Alcotest.failf "a value in the record: %s" v)
          [ marker; run; session; api_token; env.token ];
        (* The filters. *)
        let* r =
          call_json env `GET
            "/api/v1/audit?action=credential.set&actor=owner@example.com&target=GITHUB_TOKEN"
            ()
        in
        let j = expect "filtered" 200 r in
        Alcotest.(check (list string))
          "credential.set"
          [ {|{"key":"GITHUB_TOKEN","value_set":true}|} ]
          (List.map
             (fun e -> Yojson.Safe.to_string (member "changes" e))
             (items j));
        let* r = call_json env `GET "/api/v1/audit?limit=2" () in
        let first = expect "page" 200 r in
        let cursor = to_string (member "next_cursor" first) in
        let+ r =
          call_json env `GET ("/api/v1/audit?limit=2&cursor=" ^ cursor) ()
        in
        let second = expect "next page" 200 r in
        Alcotest.(check bool)
          "older" true
          (int_of_string (to_string (member "id" (List.hd (items second))))
          < int_of_string (to_string (member "id" (List.nth (items first) 1)))));
    test "every write of the UI needs its session, and is recorded" (fun env ->
        let covered = ref [] in
        let* session, csrf = log_in env in
        let* owner = owner_id env in
        let post ?(session = session) ?(csrf = csrf) route target form =
          let* p =
            expires_meanwhile env target (fun api_of ->
                ui ~api_of env ~session ~csrf `POST target ~form ())
          in
          Alcotest.(check (pair int (option string)))
            (target ^ ", expired") (303, Some "/login") (p.status, p.location);
          recorded env covered ~kind:"user" ("POST", route) (fun () ->
              let+ p = ui env ~session ~csrf `POST target ~form () in
              if p.status >= 400 then
                Alcotest.failf "POST %s: %d" target p.status;
              p)
        in
        let* _ =
          post "/vaults" "/vaults" [ ("name", "main"); ("policy", "deny") ]
        in
        let* _ =
          post "/vaults/:vault/credentials" "/vaults/main/credentials"
            [ ("key", "GITHUB_TOKEN"); ("value", marker) ]
        in
        let* _ =
          post "/vaults/:vault/credentials/oauth"
            "/vaults/main/credentials/oauth"
            [
              ("key", "OAUTH_TOKEN");
              ("token_url", env.endpoint.url);
              ("client_id", "client-1");
              ("token_auth", "post");
              ("client_secret", marker ^ " secret");
              ("refresh_token", "refresh-0");
            ]
        in
        (* Connecting: the record is written when the provider sends the
           browser back, as the user who started it. *)
        let* () =
          recorded env covered ~kind:"user"
            ("POST", "/vaults/:vault/credentials/connect") (fun () ->
              let* p =
                ui env ~session ~csrf `POST "/vaults/main/credentials/connect"
                  ~form:
                    [
                      ("key", "DRIVE_TOKEN");
                      ("authorize_url", "https://idp.example/authorize");
                      ("token_url", env.endpoint.url);
                      ("client_id", "client-1");
                      ("token_auth", "post");
                      ("client_secret", marker ^ " secret");
                    ]
                  ()
              in
              Alcotest.(check int) "to the provider" 303 p.status;
              let u = Uri.of_string (Option.get p.location) in
              let q k = Option.get (Uri.get_query_param u k) in
              let prefix = Ui.connect_cookie ^ "=" in
              let cookie =
                List.find_map
                  (fun c ->
                    if String.starts_with ~prefix c then
                      Some
                        (List.hd
                           (String.split_on_char ';'
                              (String.sub c (String.length prefix)
                                 (String.length c - String.length prefix))))
                    else None)
                  p.set_cookies
              in
              env.endpoint.code <- Some ("code-1", q "code_challenge");
              let+ p =
                ui env
                  ~extra:[ ("Cookie", prefix ^ Option.get cookie) ]
                  `GET
                  ("/oauth/callback?"
                  ^ Uri.encoded_of_query
                      [ ("code", [ "code-1" ]); ("state", [ q "state" ]) ])
                  ()
              in
              Alcotest.(check int) "connected" 200 p.status)
        in
        let service =
          [
            ("name", "github");
            ("host", "api.github.com");
            ("auth_type", "bearer");
            ("bearer_token", "GITHUB_TOKEN");
          ]
        in
        let* _ =
          post "/vaults/:vault/services" "/vaults/main/services" service
        in
        let* _ =
          post "/vaults/:vault/services/:service" "/vaults/main/services/github"
            service
        in
        let* _ =
          post "/vaults/:vault/services/:service/toggle"
            "/vaults/main/services/github/toggle" []
        in
        let* _ =
          post "/vaults/:vault/services/:service/delete"
            "/vaults/main/services/github/delete" []
        in
        let* _ =
          post "/vaults/:vault/credentials/:key/delete"
            "/vaults/main/credentials/GITHUB_TOKEN/delete" []
        in
        let* _ = post "/agents" "/agents" [ ("name", "bot") ] in
        let* _ =
          post "/vaults/:vault/agents" "/vaults/main/agents"
            [ ("agent", "bot") ]
        in
        (* Two proposals of the agent: one approved, one rejected. *)
        let* r =
          call_json env `POST "/api/v1/sessions"
            ~body:
              (`Assoc
                 [
                   ("agent", `String "bot");
                   ("vault", `String "main");
                   ("ttl_seconds", `Int 3600);
                 ])
            ()
        in
        let token = to_string (member "token" (expect "session" 201 r)) in
        let propose body =
          let+ r =
            call_json env ~auth:(Token token) `POST "/api/v1/session/proposals"
              ~body ()
          in
          to_string (member "id" (expect "propose" 201 r))
        in
        let* first =
          propose
            (`Assoc
               [
                 ( "services",
                   `List
                     [
                       `Assoc
                         [
                           ("name", `String "proposed");
                           ("host", `String "api.example.com");
                           ( "auth",
                             `Assoc
                               [
                                 ("type", `String "bearer");
                                 ("token", `String "NEW_KEY");
                               ] );
                         ];
                     ] );
                 ("credentials", `List [ `Assoc [ ("key", `String "NEW_KEY") ] ]);
               ])
        in
        let* second =
          propose
            (`Assoc
               [
                 ("credentials", `List [ `Assoc [ ("key", `String "OTHER") ] ]);
               ])
        in
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let* view =
          Lwt.map Result.get_ok
            (Store.view_proposal env.store ~vault_id:v.id first
               ~now:(Ptime_clock.now ()))
        in
        let* _ =
          post "/vaults/:vault/proposals/:id/approve"
            ("/vaults/main/proposals/" ^ first ^ "/approve")
            [ ("version", view.version); ("value-NEW_KEY", marker ^ " slot") ]
        in
        let* _ =
          post "/vaults/:vault/proposals/:id/reject"
            ("/vaults/main/proposals/" ^ second ^ "/reject")
            [ ("reason", "not now") ]
        in
        (* A proposal with an OAuth slot: the record is written by the
           button of the page after the provider. *)
        let* third =
          propose
            (`Assoc
               [
                 ( "credentials",
                   `List
                     [
                       oauth_slot env ~key:"SHEETS_TOKEN"
                         ~authorize_url:"https://idp.example/a";
                     ] );
               ])
        in
        let* () =
          recorded env covered ~kind:"user"
            ("POST", "/vaults/:vault/proposals/:id/connected") (fun () ->
              let+ a =
                approve_oauth env ~session ~csrf third
                  ~form:
                    [
                      ("confirm-slot-SHEETS_TOKEN", "on");
                      ("secret-SHEETS_TOKEN", marker ^ " secret");
                    ]
              in
              Alcotest.(check int) "approved" 303 (Option.get a.finish).status)
        in
        let* _ =
          post "/agents/:agent/sessions" "/agents/bot/sessions"
            [ ("vault", "main"); ("hours", "1") ]
        in
        let* sessions =
          Lwt.map Result.get_ok
            (Store.list_sessions env.store ~now:(Ptime_clock.now ()) ())
        in
        let* _ =
          post "/agents/:agent/sessions/:id/revoke"
            (Printf.sprintf "/agents/bot/sessions/%s/revoke"
               (List.hd sessions : Store.session).id)
            []
        in
        let* _ =
          post "/agents/:agent/run-tokens" "/agents/bot/run-tokens"
            [ ("vault", "main"); ("name", "ci") ]
        in
        let* runs =
          Lwt.map Result.get_ok (Store.list_run_tokens env.store ())
        in
        let* _ =
          post "/agents/:agent/run-tokens/:id/delete"
            (Printf.sprintf "/agents/bot/run-tokens/%s/delete"
               (List.hd runs : Store.run_token).id)
            []
        in
        let* _ =
          post "/agents/:agent/agent-tokens" "/agents/bot/agent-tokens"
            [ ("name", "prod"); ("days", "90") ]
        in
        let* keys =
          Lwt.map Result.get_ok (Store.list_agent_tokens env.store ())
        in
        let* _ =
          post "/agents/:agent/agent-tokens/:id/delete"
            (Printf.sprintf "/agents/bot/agent-tokens/%s/delete"
               (List.hd keys : Store.agent_token).id)
            []
        in
        let* _ =
          post "/vaults/:vault/agents/:agent/delete"
            "/vaults/main/agents/bot/delete" []
        in
        let* _ = post "/agents/:agent/delete" "/agents/bot/delete" [] in
        let* _ =
          post "/users" "/users"
            [
              ("email", "two@example.com");
              ("password", marker ^ " password");
              ("instance_role", "member");
            ]
        in
        let* two =
          Lwt.map
            (fun r -> (Option.get (Result.get_ok r) : Store.user).id)
            (Store.find_user_by_email env.store "two@example.com")
        in
        let* _ =
          post "/users/:id/role"
            ("/users/" ^ two ^ "/role")
            [ ("instance_role", "no-access") ]
        in
        let* _ =
          post "/vaults/:vault/members" "/vaults/main/members"
            [ ("email", "two@example.com"); ("role", "proxy") ]
        in
        let* _ =
          post "/vaults/:vault/members/:user/delete"
            ("/vaults/main/members/" ^ two ^ "/delete")
            []
        in
        let identity user_id subject =
          Lwt.map
            (fun r -> (Result.get_ok r : Store.identity).id)
            (Store.link_identity env.store ~user_id ~issuer:"https://idp.test"
               ~subject ~email:None)
        in
        let* theirs = identity two "two" in
        let* _ =
          post "/users/:id/identities/:identity/delete"
            (Printf.sprintf "/users/%s/identities/%s/delete" two theirs)
            []
        in
        let* () =
          with_idp env (fun _ api ->
              let target = "/users/" ^ two ^ "/link-url" in
              let* p =
                expires_meanwhile env target (fun api_of ->
                    ui
                      ~api_of:(fun _ -> api_of api)
                      env ~session ~csrf `POST target ~form:[] ())
              in
              Alcotest.(check (option string))
                (target ^ ", expired") (Some "/login") p.location;
              let+ _ =
                recorded env covered ~kind:"user"
                  ("POST", "/users/:id/link-url") (fun () ->
                    let+ p =
                      ui
                        ~api_of:(fun _ -> api)
                        env ~session ~csrf `POST
                        ("/users/" ^ two ^ "/link-url")
                        ~form:[] ()
                    in
                    Alcotest.(check bool) "link URL" true (p.status < 400))
              in
              ())
        in
        let* urls =
          Lwt.map Result.get_ok
            (Store.list_link_urls ~user_id:two env.store
               ~now:(Ptime_clock.now ()))
        in
        let* _ =
          post "/users/:id/link-urls/:link/delete"
            (Printf.sprintf "/users/%s/link-urls/%s/delete" two
               (List.hd urls : Store.link_url).id)
            []
        in
        let* _ = post "/users/:id/delete" ("/users/" ^ two ^ "/delete") [] in
        let* _ =
          post "/account/tokens" "/account/tokens" [ ("name", "second") ]
        in
        let* tokens =
          Lwt.map Result.get_ok (Store.list_api_tokens env.store ~user_id:owner)
        in
        let second =
          List.find (fun (k : Store.api_token) -> k.name = "second") tokens
        in
        let* _ =
          post "/account/tokens/:id/delete"
            ("/account/tokens/" ^ second.id ^ "/delete")
            []
        in
        let* mine = identity owner "owner" in
        let* _ =
          post "/account/identities/:id/delete"
            ("/account/identities/" ^ mine ^ "/delete")
            []
        in
        let* _ =
          post "/settings/logs" "/settings/logs"
            [ ("log_retention_days", "3"); ("log_max_rows_per_vault", "10") ]
        in
        let* _ =
          post "/settings/audit" "/settings/audit"
            [ ("audit_retention_days", "400") ]
        in
        let* _ =
          post "/settings/master-password" "/settings/master-password"
            [ ("current", master); ("new", marker ^ " master") ]
        in
        let* _ =
          post "/vaults/:vault/settings" "/vaults/main/settings"
            [ ("name", "main"); ("policy", "passthrough") ]
        in
        let* _ = post "/vaults/:vault/delete" "/vaults/main/delete" [] in
        (* A wrong password for an action that waits is recorded. *)
        let* p =
          ui env ~confirm:false ~session ~csrf `POST "/account/tokens"
            ~form:[ ("name", "waits") ]
            ()
        in
        let* _ =
          recorded env covered ~kind:"user" ("POST", "/reauth") (fun () ->
              ui env ~session ~csrf `POST "/reauth"
                ~form:
                  [
                    ("reauth", Option.get (reauth_key p.text));
                    ("password", "wrong password!");
                  ]
                ())
        in
        let* _ =
          post "/account/password" "/account/password"
            [ ("current", owner_password); ("new", marker ^ " owner") ]
        in
        let* session, csrf = log_in_with env (marker ^ " owner") in
        let+ _ = post ~session ~csrf "/logout" "/logout" [] in
        (* Linking an identity, or confirming an action, at the provider is
           recorded when the provider sends the user back; the POST only
           leaves for the provider. *)
        Alcotest.(check (list (pair string string)))
          "every write route"
          (List.filter
             (fun r ->
               r <> ("POST", "/account/identities")
               && r <> ("POST", "/reauth/oidc")
               && r <> ("POST", "/reauth/finish"))
             (writes expected_ui_routes))
          (List.sort_uniq compare !covered));
  ]

(* The record of logging in: a login that succeeds records [user.log_in], a
   link [identity.link], and a refused one records nothing. *)

(* The events recorded while [f] runs, oldest first. *)
let events_of env f =
  let id = function Some (e : Store.audit_event) -> e.event_id | None -> 0 in
  let* before = latest_event env in
  let* x = f () in
  let+ r = Store.list_audit env.store Store.audit_filter in
  let after =
    match r with Ok l -> l | Error e -> Alcotest.fail (Store.error_message e)
  in
  ( x,
    List.rev
      (List.filter
         (fun (e : Store.audit_event) -> e.event_id > id before)
         after) )

let event_text (e : Store.audit_event) =
  String.concat "\n"
    [
      e.event_action;
      e.actor.actor_kind;
      e.actor.actor_label;
      e.actor.auth_kind;
      Option.value ~default:"" e.actor.auth_id;
      e.event_target_kind;
      Option.value ~default:"" e.event_target_id;
      Option.value ~default:"" e.event_target_name;
      Yojson.Safe.to_string e.event_changes;
    ]

(* What an event says: the action, the actor, how it authenticated and the
   target. *)
let summary (e : Store.audit_event) =
  String.concat " "
    [
      e.event_action;
      e.actor.actor_label;
      e.actor.auth_kind;
      e.event_target_kind;
      Option.value ~default:"-" e.event_target_name;
    ]

let check_events what expected events =
  Alcotest.(check (list string)) what expected (List.map summary events)

(* None of [secrets] is in the events. A JWT, such as the ID token, starts
   with "eyJ". *)
let check_no_secrets what secrets events =
  List.iter
    (fun e ->
      let text = event_text e in
      List.iter
        (fun s ->
          if contains text s then Alcotest.failf "%s: %S in the record" what s)
        ("eyJ" :: secrets))
    events

(* The code the provider gave, and the PKCE verifier sent with it. *)
let token_secrets idp =
  match Fake_idp.token_requests idp with
  | form :: _ ->
      List.map
        (fun k ->
          match List.assoc_opt k form with
          | Some v -> v
          | None -> Alcotest.failf "no %s sent to the provider" k)
        [ "code"; "code_verifier" ]
  | [] -> Alcotest.fail "nothing sent to the provider"

let login_record_tests =
  [
    test "a password login records the user, and a refused one nothing"
      (fun env ->
        let* u = owner env in
        let login email password () =
          ui env `POST "/login"
            ~form:[ ("email", email); ("password", password) ]
            ()
        in
        let* p, events =
          events_of env (login "owner@example.com" owner_password)
        in
        Alcotest.(check int) "logged in" 303 p.status;
        check_events "recorded"
          [ "user.log_in owner@example.com password user owner@example.com" ]
          events;
        Alcotest.(check (option string))
          "the user" (Some u.id) (List.hd events).event_target_id;
        let session = Option.get p.cookie in
        check_no_secrets "login"
          [ owner_password; session; Crypto.hash_token session ]
          events;
        let* p, events =
          events_of env (login "owner@example.com" "wrong password")
        in
        Alcotest.(check int) "wrong password" 401 p.status;
        check_events "nothing for a wrong password" [] events;
        let+ p, events =
          events_of env (login "nobody@example.com" owner_password)
        in
        Alcotest.(check int) "no such user" 401 p.status;
        check_events "nothing for an unknown email" [] events);
    test "logging in with the provider records the user, and a refusal nothing"
      (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "alice" in
            let* p, events =
              events_of env (fun () -> oidc_login env api idp ~subject:"alice")
            in
            Alcotest.(check int) "logged in" 200 p.status;
            check_events "recorded"
              [ "user.log_in owner@example.com oidc user owner@example.com" ]
              events;
            let session = Option.get p.cookie in
            check_no_secrets "login"
              (session :: Crypto.hash_token session :: token_secrets idp)
              events;
            let* p, events =
              events_of env (fun () ->
                  oidc_login env api idp ~subject:"mallory")
            in
            Alcotest.(check int) "not linked" 403 p.status;
            check_events "nothing for an identity linked to no user" [] events;
            let+ p, events =
              events_of env (fun () ->
                  let* p = go env api `GET "/oidc/login" () in
                  let state =
                    Option.get
                      (Uri.get_query_param
                         (Uri.of_string (Option.get p.location))
                         "state")
                  in
                  go env api
                    ~extra:
                      [
                        ( "Cookie",
                          cookie_value
                            (Option.get (set_cookie "keystile_oidc" p)) );
                      ]
                    `GET
                    ("/oidc/callback?error=access_denied&state=" ^ state)
                    ())
            in
            Alcotest.(check int) "refused by the provider" 403 p.status;
            check_events "nothing for the provider's refusal" [] events));
    test "a link URL records the link and the login, and a refusal nothing"
      (fun env ->
        with_idp env (fun idp api ->
            let* bob, _, _ = add_user env ~email:"bob@example.com" Member in
            let* maker = owner_id env in
            let* url = Api.new_link_url api ~created_by:maker bob in
            let code =
              let u, _ = Result.get_ok url in
              List.nth (String.split_on_char '#' u) 1
            in
            let* p, events =
              events_of env (fun () ->
                  go env api `POST "/oidc/link" ~form:[ ("code", "guess") ] ())
            in
            Alcotest.(check int) "unknown code" 410 p.status;
            check_events "nothing for an unknown code" [] events;
            let* p, events =
              events_of env (fun () ->
                  let* p =
                    go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
                  in
                  Alcotest.(check int) "to the provider" 303 p.status;
                  callback env api idp ~subject:"bob-at-idp" p)
            in
            Alcotest.(check int) "linked" 200 p.status;
            check_events "recorded"
              [
                "identity.link bob@example.com oidc identity -";
                "user.log_in bob@example.com oidc user bob@example.com";
              ]
              events;
            let* ids =
              Lwt.map Result.get_ok
                (Store.list_identities ~user_id:bob.id env.store)
            in
            let link = List.hd events in
            Alcotest.(check (option string))
              "the identity" (Some (List.hd ids).id) link.event_target_id;
            Alcotest.(check string)
              "what was linked"
              (Yojson.Safe.to_string
                 (`Assoc
                    [
                      ("user_id", `String bob.id);
                      ("issuer", `String (Fake_idp.issuer idp));
                    ]))
              (Yojson.Safe.to_string link.event_changes);
            let session = Option.get p.cookie in
            check_no_secrets "link"
              (code :: Crypto.hash_token code :: session
             :: Crypto.hash_token session :: token_secrets idp)
              events;
            let* p, events =
              events_of env (fun () ->
                  go env api `POST "/oidc/link" ~form:[ ("code", code) ] ())
            in
            Alcotest.(check int) "used" 410 p.status;
            check_events "nothing for a used code" [] events;
            (* An identity linked to another user. *)
            let* carol, _, _ = add_user env ~email:"carol@example.com" Member in
            let* maker = owner_id env in
            let* url = Api.new_link_url api ~created_by:maker carol in
            let code =
              let u, _ = Result.get_ok url in
              List.nth (String.split_on_char '#' u) 1
            in
            let+ p, events =
              events_of env (fun () ->
                  let* p =
                    go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
                  in
                  callback env api idp ~subject:"bob-at-idp" p)
            in
            Alcotest.(check int) "already linked" 409 p.status;
            check_events "nothing for a conflict" [] events));
    test
      "linking from the account page records the link, and a conflict nothing"
      (fun env ->
        with_idp env (fun idp api ->
            let* session, csrf = log_in env in
            let start () =
              ui
                ~api_of:(fun _ -> api)
                env ~session ~csrf `POST "/account/identities" ~form:[] ()
            in
            let* p, events =
              events_of env (fun () ->
                  let* p = start () in
                  callback env api idp ~subject:"alice" p)
            in
            Alcotest.(check int) "linked" 200 p.status;
            check_events "recorded"
              [ "identity.link owner@example.com oidc identity -" ]
              events;
            check_no_secrets "link" (token_secrets idp) events;
            let* bob, _, _ = add_user env ~email:"bob@example.com" Member in
            let* _ =
              Store.link_identity env.store ~user_id:bob.id
                ~issuer:(Fake_idp.issuer idp) ~subject:"bob-at-idp" ~email:None
            in
            let+ p, events =
              events_of env (fun () ->
                  let* p = start () in
                  callback env api idp ~subject:"bob-at-idp" p)
            in
            Alcotest.(check int) "already linked" 409 p.status;
            check_events "nothing for a conflict" [] events));
    test "the log of a new link is one line, whatever the subject" (fun env ->
        with_idp env (fun idp api ->
            let* bob, _, _ = add_user env ~email:"bob@example.com" Member in
            let* maker = owner_id env in
            let* url = Api.new_link_url api ~created_by:maker bob in
            let code =
              let u, _ = Result.get_ok url in
              List.nth (String.split_on_char '#' u) 1
            in
            let+ p, log =
              logged (fun () ->
                  let* p =
                    go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
                  in
                  callback env api idp ~subject:"bob\nat the\r\nIdP\194\155" p)
            in
            Alcotest.(check int) "linked" 200 p.status;
            let sub = "bob%0Aat%20the%0D%0AIdP%C2%9B"
            and issuer = Fake_idp.issuer idp in
            check_contains "the link" log
              (Printf.sprintf
                 "OIDC: linked %s at %s to user %s with a link URL\n" sub issuer
                 bob.id);
            check_contains "the login" log
              (Printf.sprintf "OIDC login: user %s as %s at %s\n" bob.id sub
                 issuer)));
  ]

(* OAuth credentials through the API, against the fake token endpoint. *)
let oauth_body ?(extra = []) ?(token_url = "") env =
  `Assoc
    [
      ( "oauth",
        `Assoc
          ([
             ( "token_url",
               `String (if token_url = "" then env.endpoint.url else token_url)
             );
             ("client_id", `String "client-1");
             ("token_auth", `String "post");
             ("client_secret", `String "the-client-secret");
             ("scopes", `String "read write");
             ("refresh_token", `String "refresh-0");
           ]
          @ extra) );
    ]

let has_secret text =
  List.exists (contains text)
    [ "refresh-0"; "refresh-1"; "the-client-secret"; "access-1" ]

let oauth_tests =
  [
    test "an OAuth credential is refreshed when it is set" (fun env ->
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/TOKEN"
            ~body:(oauth_body env) ()
        in
        let _ = expect "set" 204 r in
        Alcotest.(check int) "refreshed" 1 env.endpoint.issued;
        let* status, text =
          call env `GET "/api/v1/vaults/main/credentials" ()
        in
        Alcotest.(check int) "list" 200 status;
        if has_secret text then Alcotest.failf "a secret is listed: %s" text;
        let c = List.hd (items (Yojson.Safe.from_string text)) in
        Alcotest.(check string) "type" "oauth" (to_string (member "type" c));
        let o = member "oauth" c in
        Alcotest.(check string)
          "token_auth" "post"
          (to_string (member "token_auth" o));
        Alcotest.(check string)
          "scopes" "read write"
          (to_string (member "scopes" o));
        Alcotest.(check bool) "expires" true (member "expires_at" o <> `Null);
        Alcotest.(check bool) "no error" true (member "last_error" o = `Null);
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let* r =
          Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"TOKEN"
        in
        let r = Option.get (Result.get_ok r) in
        Alcotest.(check (result string string))
          "the rotated refresh token" (Ok "refresh-1")
          (Crypto.open_ env.api.dek
             ~context:(Store.refresh_token_context ~vault_id:v.id ~key:"TOKEN")
             r.secrets.refresh_token);
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/TOKEN"
            ~body:(`Assoc [ ("value", `String "static") ])
            ()
        in
        let _ = expect "static again" 204 r in
        let+ r = call_json env `GET "/api/v1/vaults/main/credentials" () in
        let c = List.hd (items (expect "list" 200 r)) in
        Alcotest.(check string) "type" "static" (to_string (member "type" c));
        Alcotest.(check bool) "no oauth" true (member "oauth" c = `Null));
    test "OAuth fields are checked" (fun env ->
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let put what body =
          let+ r =
            call_json env `PUT "/api/v1/vaults/main/credentials/TOKEN" ~body ()
          in
          ignore (expect what 422 r)
        in
        let* () =
          put "unknown field"
            (oauth_body ~extra:[ ("token_type", `String "x") ] env)
        in
        let* () =
          put "both"
            (`Assoc
               [
                 ("value", `String "v");
                 ("oauth", member "oauth" (oauth_body env));
               ])
        in
        let* () = put "neither" (`Assoc []) in
        let* () =
          put "http" (oauth_body ~token_url:"http://localhost/token" env)
        in
        let* () =
          put "no secret for basic"
            (`Assoc
               [
                 ( "oauth",
                   `Assoc
                     [
                       ("token_url", `String env.endpoint.url);
                       ("client_id", `String "c");
                       ("token_auth", `String "basic");
                       ("refresh_token", `String "refresh-0");
                     ] );
               ])
        in
        let* () =
          put "no refresh token"
            (`Assoc
               [
                 ( "oauth",
                   `Assoc
                     [
                       ("token_url", `String env.endpoint.url);
                       ("client_id", `String "c");
                     ] );
               ])
        in
        let+ () =
          put "oauth not an object" (`Assoc [ ("oauth", `String "x") ])
        in
        Alcotest.(check int)
          "nothing asked" 0
          (List.length env.endpoint.requests));
    test "a refresh token that the endpoint refuses is not stored" (fun env ->
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        env.endpoint.answer <- Echo 400;
        let* status, text =
          call env `PUT "/api/v1/vaults/main/credentials/TOKEN"
            ~body:(oauth_body env) ()
        in
        Alcotest.(check int) "status" 422 status;
        if has_secret text then Alcotest.failf "a secret is shown: %s" text;
        let j = Yojson.Safe.from_string text in
        Alcotest.(check string)
          "code" "oauth_refresh_failed"
          (to_string (member "error" j));
        check_contains "message"
          (to_string (member "message" j))
          "HTTP 400 invalid_grant";
        let+ r = call_json env `GET "/api/v1/vaults/main/credentials" () in
        Alcotest.(check int)
          "none" 0
          (List.length (items (expect "list" 200 r))));
    test "an OAuth credential through the form" (fun env ->
        let* session, csrf = log_in env in
        let post target form = ui env ~session ~csrf `POST target ~form () in
        let* _ = post "/vaults" [ ("name", "prod"); ("policy", "deny") ] in
        let form ?(refresh_token = "refresh-0") () =
          [
            ("key", "SLACK_TOKEN");
            ("token_url", env.endpoint.url);
            ("client_id", "client-1");
            ("token_auth", "basic");
            ("client_secret", "the-client-secret");
            ("scopes", "");
            ("refresh_token", refresh_token);
          ]
        in
        let* p = ui env ~session `GET "/vaults/prod/credentials" () in
        check_contains "the form" p.text
          "action=\"/vaults/prod/credentials/oauth\"";
        check_contains "its anchor" p.text "id=\"new-oauth\"";
        let* p = post "/vaults/prod/credentials/oauth" (form ()) in
        Alcotest.(check int) "set" 303 p.status;
        let* p = ui env ~session `GET "/vaults/prod/credentials" () in
        check_contains "tag" p.text ">OAuth</span>";
        if has_secret p.text then Alcotest.fail "a secret is shown";
        (* Refused: the form again, with the code and what was typed, but
           not the secrets. *)
        env.endpoint.answer <- Echo 400;
        let* p =
          post "/vaults/prod/credentials/oauth"
            (form ~refresh_token:"refresh-1" ())
        in
        Alcotest.(check int) "refused" 200 p.status;
        check_contains "the code" p.text "HTTP 400 invalid_grant";
        check_contains "kept" p.text "value=\"client-1\"";
        if has_secret p.text then Alcotest.fail "a secret is shown back";
        (* Stopped, as the proxy would leave it: shown, with a way to set it
           again, filled from the credential. *)
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "prod") in
        let* r =
          Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"SLACK_TOKEN"
        in
        let r = Option.get (Result.get_ok r) in
        let* _ =
          Store.fail_refresh env.store ~credential_id:r.credential_id
            ~generation:r.generation ~error:"HTTP 400 invalid_grant" ~stop:true
            ~retry_at:None ~now:(Ptime_clock.now ())
        in
        let* p = ui env ~session `GET "/vaults/prod/credentials" () in
        check_contains "stopped" p.text
          "Refresh stopped: HTTP 400 invalid_grant";
        check_contains "set again" p.text
          "href=\"/vaults/prod/credentials?oauth=SLACK_TOKEN#new-oauth\"";
        let+ p =
          ui env ~session `GET "/vaults/prod/credentials?oauth=SLACK_TOKEN" ()
        in
        check_contains "filled" p.text "value=\"SLACK_TOKEN\"";
        check_contains "token auth" p.text "value=\"basic\" selected";
        if has_secret p.text then Alcotest.fail "a secret is filled in");
    test "an OAuth credential connected through the provider" (fun env ->
        let* session, csrf = log_in env in
        let* _ =
          ui env ~session ~csrf `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny") ]
            ()
        in
        let* p = ui env ~session `GET "/vaults/prod/credentials" () in
        check_contains "the form" p.text
          "action=\"/vaults/prod/credentials/connect\"";
        check_contains "the redirect URL" p.text
          "https://keystile.example/oauth/callback";
        let authorize = "https://idp.example/authorize?access_type=offline" in
        (* Starts a connection: the browser goes to the provider, with a
           cookie for the way back. *)
        let start ?(key = "DRIVE_TOKEN") () =
          let+ p =
            ui env ~session ~csrf `POST "/vaults/prod/credentials/connect"
              ~form:
                [
                  ("key", key);
                  ("authorize_url", authorize);
                  ("token_url", env.endpoint.url);
                  ("client_id", "client-1");
                  ("token_auth", "post");
                  ("client_secret", "the-client-secret");
                  ("scopes", "drive");
                ]
              ()
          in
          Alcotest.(check int) "to the provider" 303 p.status;
          let u = Uri.of_string (Option.get p.location) in
          Alcotest.(check string) "host" "idp.example" (Option.get (Uri.host u));
          let q k = Option.get (Uri.get_query_param u k) in
          Alcotest.(check string) "kept" "offline" (q "access_type");
          Alcotest.(check string) "scope" "drive" (q "scope");
          if contains (Uri.to_string u) "the-client-secret" then
            Alcotest.fail "the secret goes to the browser";
          let cookie =
            List.find_map
              (fun c ->
                let prefix = Ui.connect_cookie ^ "=" in
                if String.starts_with ~prefix c then
                  Some
                    (List.hd
                       (String.split_on_char ';'
                          (String.sub c (String.length prefix)
                             (String.length c - String.length prefix))))
                else None)
              p.set_cookies
          in
          check_contains "Lax" (String.concat "\n" p.set_cookies) "SameSite=Lax";
          (Option.get cookie, q "state", q "code_challenge")
        in
        (* The provider sends the browser back without the Strict session
           cookie. *)
        let back ?cookie query =
          ui env
            ~extra:
              (match cookie with
              | Some c -> [ ("Cookie", Ui.connect_cookie ^ "=" ^ c) ]
              | None -> [])
            `GET
            ("/oauth/callback?" ^ Uri.encoded_of_query query)
            ()
        in
        let* cookie, state, challenge = start () in
        env.endpoint.code <- Some ("code-1", challenge);
        let* p =
          back ~cookie [ ("code", [ "code-1" ]); ("state", [ state ]) ]
        in
        Alcotest.(check int) "connected" 200 p.status;
        check_contains "moves on" p.text "url=/vaults/prod/credentials";
        let form = List.hd env.endpoint.requests |> snd in
        Alcotest.(check (option string))
          "with the secret" (Some "the-client-secret")
          (List.assoc_opt "client_secret" form);
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "prod") in
        let* r =
          Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"DRIVE_TOKEN"
        in
        let r = Option.get (Result.get_ok r) in
        Alcotest.(check string)
          "the provider's refresh token" "refresh-1"
          (Result.get_ok
             (Crypto.open_ env.api.dek
                ~context:
                  (Store.refresh_token_context ~vault_id:v.id ~key:"DRIVE_TOKEN")
                r.secrets.refresh_token));
        let* p = ui env ~session `GET "/vaults/prod/credentials" () in
        check_contains "tag" p.text ">OAuth</span>";
        check_contains "connect again" p.text
          "href=\"/vaults/prod/credentials?connect=DRIVE_TOKEN#connect-oauth\"";
        if has_secret p.text then Alcotest.fail "a secret is shown";
        let* p =
          ui env ~session `GET "/vaults/prod/credentials?connect=DRIVE_TOKEN" ()
        in
        check_contains "filled" p.text "access_type=offline";
        (* Used once. *)
        let* p =
          back ~cookie [ ("code", [ "code-1" ]); ("state", [ state ]) ]
        in
        Alcotest.(check int) "used" 403 p.status;
        (* Another browser, or none. *)
        let* _, state, _ = start () in
        let* p = back [ ("code", [ "code-1" ]); ("state", [ state ]) ] in
        Alcotest.(check int) "no cookie" 403 p.status;
        (* A state that is not the connection's. *)
        let* cookie, _, _ = start () in
        let* p = back ~cookie [ ("code", [ "x" ]); ("state", [ "other" ]) ] in
        Alcotest.(check int) "state" 403 p.status;
        (* The provider refused; its own text is not shown. *)
        let* cookie, state, _ = start () in
        let* p =
          back ~cookie
            [
              ("error", [ "access_denied" ]);
              ("error_description", [ "the user said no" ]);
              ("state", [ state ]);
            ]
        in
        Alcotest.(check int) "refused" 400 p.status;
        check_contains "the code" p.text "access_denied";
        if contains p.text "the user said no" then
          Alcotest.fail "the provider's text is shown";
        check_contains "back" p.text "href=\"/vaults/prod/credentials\"";
        (* The user lost the right to set credentials while the browser was
           at the provider: nothing is stored. *)
        let* owner = owner_id env in
        let set_role role =
          Lwt.map
            (fun r -> ignore (Result.get_ok r))
            (Store.set_member env.store ~vault_id:v.id ~user_id:owner ~role
               ~created_by:None)
        in
        let* cookie, state, challenge = start ~key:"LOST_TOKEN" () in
        let* () = set_role Role.Proxy in
        env.endpoint.code <- Some ("code-3", challenge);
        let* p =
          back ~cookie [ ("code", [ "code-3" ]); ("state", [ state ]) ]
        in
        Alcotest.(check int) "no longer a member" 403 p.status;
        let* r =
          Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"LOST_TOKEN"
        in
        Alcotest.(check bool) "not stored" true (Result.get_ok r = None);
        let* () = set_role Role.Admin in
        (* No refresh token: nothing to refresh with. *)
        env.endpoint.rotate <- false;
        let* cookie, state, challenge = start ~key:"OTHER" () in
        env.endpoint.code <- Some ("code-2", challenge);
        let* p =
          back ~cookie [ ("code", [ "code-2" ]); ("state", [ state ]) ]
        in
        Alcotest.(check int) "no refresh token" 502 p.status;
        (* A wrong form is shown again, without the secret. *)
        let* p =
          ui env ~session ~csrf `POST "/vaults/prod/credentials/connect"
            ~form:
              [
                ("key", "X_TOKEN");
                ("authorize_url", "http://idp.example/authorize");
                ("token_url", env.endpoint.url);
                ("client_id", "client-1");
                ("token_auth", "post");
                ("client_secret", "the-client-secret");
              ]
            ()
        in
        Alcotest.(check int) "invalid" 200 p.status;
        check_contains "why" p.text "authorize_url is not an https URL";
        if has_secret p.text then Alcotest.fail "a secret is shown back";
        let+ l = Store.list_credentials env.store ~vault_id:v.id in
        Alcotest.(check (list string))
          "only the connected one" [ "DRIVE_TOKEN" ]
          (List.map (fun (c : Store.credential) -> c.key) (Result.get_ok l)));
    test "the log has no codes or states of the callbacks" (fun env ->
        let+ (), log =
          logged (fun () ->
              with_idp env (fun _ api ->
                  let api =
                    { api with connect_callback = env.api.connect_callback }
                  in
                  let send ?(meth = `GET) ?(headers = []) ?(body = "") target =
                    let req =
                      Dream.request ~method_:meth ~target ~headers body
                    in
                    let* resp =
                      Keystile_web.Access_log.middleware (Web.handler api) req
                    in
                    Lwt.map ignore (Dream.body resp)
                  in
                  let* () =
                    send "/oidc/callback?code=SECRETCODE&state=SECRETSTATE"
                  in
                  let* () =
                    send "/oauth/callback?code=SECRETCODE&state=SECRETSTATE"
                  in
                  (* Starting a connection redirects to the provider with a
                     state in the Location. *)
                  let* session, csrf = log_in env in
                  let* _ =
                    ui env ~session ~csrf `POST "/vaults"
                      ~form:[ ("name", "prod"); ("policy", "deny") ]
                      ()
                  in
                  send ~meth:`POST
                    ~headers:
                      [
                        ("Cookie", Ui.cookie_name ^ "=" ^ session);
                        ("X-CSRF-Token", csrf);
                        ("Content-Type", "application/x-www-form-urlencoded");
                      ]
                    ~body:
                      (Dream.to_form_urlencoded
                         [
                           ("key", "DRIVE_TOKEN");
                           ("authorize_url", "https://idp.example/authorize");
                           ("token_url", env.endpoint.url);
                           ("client_id", "client-1");
                         ])
                    "/vaults/prod/credentials/connect"))
        in
        check_contains "the OIDC callback is logged" log "GET /oidc/callback ";
        check_contains "the OAuth callback is logged" log "GET /oauth/callback ";
        check_contains "the connection is logged" log
          "POST /vaults/prod/credentials/connect 303";
        List.iter
          (fun secret ->
            if contains log secret then
              Alcotest.failf "%S is in the log:\n%s" secret log)
          [ "SECRETCODE"; "SECRETSTATE"; "state="; "code_challenge" ]);
    test "a request is one line of the log, whatever its method and path"
      (fun env ->
        let+ (), log =
          logged (fun () ->
              Dream.request ~method_:(`Method "G\027T")
                ~target:"/a\nb\194\155/%0A/\233\141\181?q" ""
              |> Keystile_web.Access_log.middleware (Web.handler env.api)
              |> Lwt.map ignore)
        in
        check_contains "escaped" log " G%1BT /a%0Ab%C2%9B/%0A/鍵 404 in ");
    test "connecting is off without a public URL" (fun env ->
        let api_of (a : Api.t) = { a with connect_callback = None } in
        let* session, csrf = log_in env in
        let* _ =
          ui ~api_of env ~session ~csrf `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny") ]
            ()
        in
        let* p = ui ~api_of env ~session `GET "/vaults/prod/credentials" () in
        if contains p.text "connect-oauth" then Alcotest.fail "offered";
        let* p =
          ui ~api_of env ~session ~csrf `POST "/vaults/prod/credentials/connect"
            ~form:[ ("key", "A") ]
            ()
        in
        Alcotest.(check int) "refused" 404 p.status;
        let+ p = ui ~api_of env `GET "/oauth/callback?code=x&state=y" () in
        Alcotest.(check int) "no callback" 404 p.status);
  ]

(* The service catalog: what the API serves, that the API takes every
   template as a service, and the template in the service form. *)
let catalog_tests =
  [
    test "every template of the catalog is a service the API takes" (fun env ->
        let* r = call_json env `GET "/api/v1/catalog" () in
        let entries = Yojson.Safe.Util.to_list (expect "catalog" 200 r) in
        Alcotest.(check int)
          "all of them"
          (List.length Keystile_catalog.all)
          (List.length entries);
        let* r =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let _ = expect "vault" 201 r in
        Lwt_list.iter_s
          (fun e ->
            let name = to_string (member "name" e) in
            Alcotest.(check bool)
              (name ^ ": docs_url") true
              (String.starts_with ~prefix:"https://"
                 (to_string (member "docs_url" e)));
            let service =
              match e with
              | `Assoc kvs ->
                  `Assoc
                    (List.filter
                       (fun (k, _) -> k <> "title" && k <> "docs_url")
                       kvs)
              | j -> j
            in
            (* A service needs its credentials in the vault. *)
            let keys =
              match Keystile_core.Json.service_of_json service with
              | Ok s -> Keystile_core.Service.keys s
              | Error m -> Alcotest.failf "%s: %s" name m
            in
            let* () =
              Lwt_list.iter_s
                (fun k ->
                  let+ r =
                    call_json env `PUT
                      ("/api/v1/vaults/main/credentials/" ^ k)
                      ~body:(`Assoc [ ("value", `String "a value") ])
                      ()
                  in
                  ignore (expect k 204 r))
                keys
            in
            let+ r =
              call_json env `POST "/api/v1/vaults/main/services" ~body:service
                ()
            in
            ignore (expect name 201 r))
          entries);
    test "an agent's session reads the catalog, a run token does not"
      (fun env ->
        let* _ =
          call_json env `POST "/api/v1/vaults"
            ~body:(`Assoc [ ("name", `String "main") ])
            ()
        in
        let* _ =
          call_json env `POST "/api/v1/agents"
            ~body:(`Assoc [ ("name", `String "bot") ])
            ()
        in
        let* _ = call_json env `PUT "/api/v1/agents/bot/vaults/main" () in
        let target =
          `Assoc [ ("agent", `String "bot"); ("vault", `String "main") ]
        in
        let* r = call_json env `POST "/api/v1/sessions" ~body:target () in
        let session = to_string (member "token" (expect "session" 201 r)) in
        let* r =
          call_json env `POST "/api/v1/run-tokens"
            ~body:
              (`Assoc
                 [
                   ("name", `String "ci");
                   ("agent", `String "bot");
                   ("vault", `String "main");
                 ])
            ()
        in
        let run = to_string (member "token" (expect "run token" 201 r)) in
        let* r =
          call_json env ~auth:(Token session) `GET "/api/v1/catalog" ()
        in
        let _ = expect "session" 200 r in
        let* r = call_json env ~auth:(Token run) `GET "/api/v1/catalog" () in
        let _ = expect "run token" 403 r in
        let* r =
          call_json env ~auth:(Token "ks_sess_nope") `GET "/api/v1/catalog" ()
        in
        let _ = expect "unknown session" 401 r in
        let* r = call_json env `DELETE "/api/v1/vaults/main" () in
        let _ = expect "delete the vault" 204 r in
        let+ r =
          call_json env ~auth:(Token session) `GET "/api/v1/catalog" ()
        in
        ignore (expect "a session that ended" 401 r));
    test "a template fills the service form" (fun env ->
        let* session, csrf = log_in env in
        let* _ =
          ui env ~session ~csrf `POST "/vaults"
            ~form:[ ("name", "prod"); ("policy", "deny") ]
            ()
        in
        let* p = ui env ~session `GET "/vaults/prod/services/new" () in
        Alcotest.(check int) "form" 200 p.status;
        check_contains "the choice" p.text
          {|<option value="github">GitHub</option>|};
        let* p =
          ui env ~session `GET "/vaults/prod/services/new?template=gitlab" ()
        in
        Alcotest.(check int) "filled" 200 p.status;
        check_contains "selected" p.text {|value="gitlab" selected|};
        check_contains "host" p.text {|value="gitlab.com"|};
        check_contains "header" p.text {|value="PRIVATE-TOKEN"|};
        check_contains "key" p.text {|value="GITLAB_TOKEN"|};
        check_contains "docs" p.text
          "https://docs.gitlab.com/api/rest/authentication/";
        let* p =
          ui env ~session `GET "/vaults/prod/services/new?template=%3Cb%3E" ()
        in
        Alcotest.(check int) "unknown" 200 p.status;
        check_contains "unknown" p.text "There is no template named &lt;b&gt;";
        (* Filling the form saves nothing. *)
        let+ r = call_json env `GET "/api/v1/vaults/prod/services" () in
        Alcotest.(check int)
          "nothing saved" 0
          (List.length (items (expect "list" 200 r))));
  ]

(* Proposals: what an agent sends, what it may not, and what people read. *)

(* A vault "main" with GITHUB_TOKEN, and a session of [agent] on it. *)
let proposal_setup ?(agent = "bot") ?(vault = true) env =
  let* () =
    if vault then
      let* r =
        call_json env `POST "/api/v1/vaults"
          ~body:(`Assoc [ ("name", `String "main") ])
          ()
      in
      let _ = expect "vault" 201 r in
      let+ r =
        call_json env `PUT "/api/v1/vaults/main/credentials/GITHUB_TOKEN"
          ~body:(`Assoc [ ("value", `String marker) ])
          ()
      in
      ignore (expect "credential" 204 r)
    else Lwt.return_unit
  in
  let* r =
    call_json env `POST "/api/v1/agents"
      ~body:(`Assoc [ ("name", `String agent) ])
      ()
  in
  let _ = expect "agent" 201 r in
  let* r =
    call_json env `PUT (Printf.sprintf "/api/v1/agents/%s/vaults/main" agent) ()
  in
  let _ = expect "grant" 204 r in
  let+ r =
    call_json env `POST "/api/v1/sessions"
      ~body:
        (`Assoc
           [
             ("agent", `String agent);
             ("vault", `String "main");
             ("label", `String "job-1");
             (* Past a proposal's 24 hours. *)
             ("ttl_seconds", `Int (3 * 24 * 3600));
           ])
      ()
  in
  to_string (member "token" (expect "session" 201 r))

let propose env session body =
  call_json env ~auth:(Token session) `POST "/api/v1/session/proposals" ~body ()

let slot ?(extra = []) key = `Assoc ([ ("key", `String key) ] @ extra)

let a_service ?(name = "example") ?(key = "EXAMPLE_KEY") ?(extra = []) host =
  `Assoc
    ([
       ("name", `String name);
       ("host", `String host);
       ("auth", `Assoc [ ("type", `String "bearer"); ("token", `String key) ]);
     ]
    @ extra)

let proposal_tests =
  [
    test "an agent proposes, and members read it" (fun env ->
        let* session = proposal_setup env in
        let* r =
          propose env session
            (`Assoc
               [
                 ("services", `List [ a_service "api.example.com" ]);
                 ( "credentials",
                   `List
                     [
                       slot "EXAMPLE_KEY"
                         ~extra:
                           [
                             ("description", `String "The API key");
                             ( "obtain_url",
                               `String "https://example.com/settings/keys" );
                           ];
                     ] );
                 ("message", `String "I need example.com for the task.");
               ])
        in
        let p = expect "propose" 201 r in
        let id = to_string (member "id" p) in
        Alcotest.(check string)
          "pending" "pending"
          (to_string (member "status" p));
        Alcotest.(check string)
          "url"
          ("https://keystile.example/vaults/main/proposals/" ^ id)
          (to_string (member "url" p));
        Alcotest.(check string)
          "label" "job-1"
          (to_string (member "session_label" p));
        Alcotest.(check bool)
          "no decided_by for the agent" true
          (member "decided_by" p = `Null
          && not (List.mem_assoc "decided_by" (Yojson.Safe.Util.to_assoc p)));
        let* r =
          call_json env ~auth:(Token session) `GET
            ("/api/v1/session/proposals/" ^ id)
            ()
        in
        let _ = expect "agent reads it" 200 r in
        let* r = call_json env `GET "/api/v1/vaults/main/proposals" () in
        let l = items (expect "list" 200 r) in
        Alcotest.(check (list string))
          "listed" [ id ]
          (List.map (fun j -> to_string (member "id" j)) l);
        let* r =
          call_json env `GET "/api/v1/vaults/main/proposals?status=approved" ()
        in
        Alcotest.(check int)
          "filtered" 0
          (List.length (items (expect "f" 200 r)));
        let* r =
          call_json env `GET "/api/v1/vaults/main/proposals?status=done" ()
        in
        let _ = expect "unknown status" 422 r in
        let* r =
          call_json env `GET ("/api/v1/vaults/main/proposals/" ^ id) ()
        in
        let j = expect "get" 200 r in
        Alcotest.(check string)
          "obtain_url kept as text" "https://example.com/settings/keys"
          (to_string
             (member "obtain_url"
                (List.hd (Yojson.Safe.Util.to_list (member "credentials" j)))));
        (* Nothing was applied. *)
        let+ r = call_json env `GET "/api/v1/vaults/main/services" () in
        Alcotest.(check int)
          "no service" 0
          (List.length (items (expect "s" 200 r))));
    test "a proposal with a stray % in a path prefix is refused" (fun env ->
        let* session = proposal_setup env in
        let with_prefix prefix =
          match a_service "api.example.com" with
          | `Assoc l -> `Assoc (("path_prefix", `String prefix) :: l)
          | j -> j
        in
        let* r =
          propose env session
            (`Assoc
               [
                 ("services", `List [ with_prefix "/a/%2%45%2%45/" ]);
                 ("credentials", `List [ slot "EXAMPLE_KEY" ]);
               ])
        in
        let _ = expect "refused" 422 r in
        let* r =
          propose env session
            (`Assoc
               [
                 ("services", `List [ with_prefix "/a/" ]);
                 ("credentials", `List [ slot "EXAMPLE_KEY" ]);
               ])
        in
        let _ = expect "taken" 201 r in
        let+ r = call_json env `GET "/api/v1/vaults/main/proposals" () in
        Alcotest.(check int)
          "listed" 1
          (List.length (items (expect "list" 200 r))));
    test "a proposal never takes a value" (fun env ->
        let* session = proposal_setup env in
        let* r =
          propose env session
            (`Assoc
               [
                 ( "credentials",
                   `List [ slot "NEW_KEY" ~extra:[ ("value", `String marker) ] ]
                 );
               ])
        in
        let j = expect "value" 422 r in
        check_contains "message"
          (to_string (member "message" j))
          "takes no value";
        let* r = call_json env `GET "/api/v1/vaults/main/proposals" () in
        let listed = Yojson.Safe.to_string (expect "list" 200 r) in
        let+ r = call_json env `GET "/api/v1/audit?limit=1000" () in
        let audit = Yojson.Safe.to_string (expect "audit" 200 r) in
        Alcotest.(check bool) "nothing stored" false (contains listed marker);
        Alcotest.(check bool) "nothing recorded" false (contains audit marker));
    test "what a proposal may not contain" (fun env ->
        let* session = proposal_setup env in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/OAUTH_TOKEN"
            ~body:
              (`Assoc
                 [
                   ( "oauth",
                     `Assoc
                       [
                         ("token_url", `String env.endpoint.url);
                         ("client_id", `String "client-1");
                         ("refresh_token", `String "refresh-0");
                       ] );
                 ])
            ()
        in
        let _ = expect "oauth credential" 204 r in
        let refused what body =
          let+ r = propose env session body in
          ignore (expect what 422 r)
        in
        let services l = `Assoc [ ("services", `List l) ] in
        let* () = refused "empty" (`Assoc []) in
        let* () =
          refused "unknown slot field"
            (`Assoc
               [
                 ("credentials", `List [ slot "K" ~extra:[ ("secret", `Null) ] ]);
               ])
        in
        let* () =
          refused "a bad key" (`Assoc [ ("credentials", `List [ slot "k" ]) ])
        in
        let* () =
          refused "a key twice"
            (`Assoc [ ("credentials", `List [ slot "K"; slot "K" ]) ])
        in
        let* () = refused "a bad service" (services [ a_service "*.*" ]) in
        let* () =
          refused "a missing credential"
            (services [ a_service "api.example.com" ])
        in
        let* () =
          refused "an OAuth credential"
            (services [ a_service ~key:"OAUTH_TOKEN" "api.example.com" ])
        in
        let* () =
          refused "an OAuth slot"
            (`Assoc [ ("credentials", `List [ slot "OAUTH_TOKEN" ]) ])
        in
        (* The rule of another service: refused before anyone enters a
           value. *)
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:
              (a_service ~name:"github" ~key:"GITHUB_TOKEN" "api.github.com")
            ()
        in
        let _ = expect "a service" 201 r in
        let* r =
          propose env session
            (services
               [ a_service ~name:"other" ~key:"GITHUB_TOKEN" "api.github.com" ])
        in
        check_contains "taken"
          (to_string (member "message" (expect "same rule" 409 r)))
          "exists: github";
        (* What only a person sets, each refused with what it is. *)
        let* () =
          Lwt_list.iter_s
            (fun (k, v) ->
              let+ r =
                propose env session
                  (services
                     [
                       (match
                          a_service ~key:"GITHUB_TOKEN" "api.example.com"
                        with
                       | `Assoc l -> `Assoc (l @ [ (k, v) ])
                       | j -> j);
                     ])
              in
              let j = expect k 422 r in
              check_contains k (to_string (member "message" j)) k)
            [
              ("enabled", `Bool false);
              ( "substitutions",
                `List
                  [
                    `Assoc
                      [
                        ("key", `String "GITHUB_TOKEN");
                        ("in", `List [ `String "body" ]);
                      ];
                  ] );
              ("substitution_headers", `List [ `String "X-Key" ]);
              ("substitution_query_params", `List [ `String "key" ]);
            ]
        in
        let* () =
          refused "a service twice"
            (services
               [
                 a_service ~key:"GITHUB_TOKEN" "a.example.com";
                 a_service ~key:"GITHUB_TOKEN" "b.example.com";
               ])
        in
        let* () =
          refused "too many services"
            (services
               (List.init 11 (fun i ->
                    a_service ~key:"GITHUB_TOKEN"
                      ~name:(Printf.sprintf "s%02d" i)
                      (Printf.sprintf "s%d.example.com" i))))
        in
        let* () =
          refused "too many slots"
            (`Assoc
               [
                 ( "credentials",
                   `List (List.init 11 (fun i -> slot (Printf.sprintf "K%d" i)))
                 );
               ])
        in
        let* () =
          refused "a long message"
            (`Assoc
               [
                 ("credentials", `List [ slot "K" ]);
                 ("message", `String (String.make 2001 'a'));
               ])
        in
        let* () =
          refused "not UTF-8"
            (`Assoc
               [
                 ("credentials", `List [ slot "K" ]);
                 ("message", `String "caf\xe9");
               ])
        in
        (* 2,000 characters of Japanese are fine. *)
        let+ r =
          propose env session
            (`Assoc
               [
                 ("credentials", `List [ slot "K" ]);
                 ( "message",
                   `String
                     (String.concat ""
                        (List.init 2000 (fun _ -> "\xe3\x81\x82"))) );
               ])
        in
        ignore (expect "2,000 characters" 201 r));
    test "who may send and read proposals" (fun env ->
        let* session = proposal_setup env in
        let* other = proposal_setup ~vault:false ~agent:"other" env in
        let body = `Assoc [ ("credentials", `List [ slot "NEW_KEY" ]) ] in
        let* r = propose env session body in
        let id = to_string (member "id" (expect "propose" 201 r)) in
        let* r =
          call_json env ~auth:(Token other) `GET
            ("/api/v1/session/proposals/" ^ id)
            ()
        in
        let _ = expect "another agent's" 404 r in
        let* r = call_json env `POST "/api/v1/session/proposals" ~body () in
        let _ = expect "an API token" 403 r in
        let* r =
          call_json env `POST "/api/v1/run-tokens"
            ~body:
              (`Assoc
                 [
                   ("name", `String "ci");
                   ("agent", `String "bot");
                   ("vault", `String "main");
                 ])
            ()
        in
        let run = to_string (member "token" (expect "run token" 201 r)) in
        let* r =
          call_json env ~auth:(Token run) `POST "/api/v1/session/proposals"
            ~body ()
        in
        let _ = expect "a run token" 403 r in
        let* r =
          call_json env ~auth:Anonymous `POST "/api/v1/session/proposals" ~body
            ()
        in
        let _ = expect "no token" 401 r in
        let* r =
          call_json env `PATCH "/api/v1/vaults/main"
            ~body:(`Assoc [ ("proposals_enabled", `Bool false) ])
            ()
        in
        let v = expect "turn off" 200 r in
        Alcotest.(check bool)
          "off" false
          (Yojson.Safe.Util.to_bool (member "proposals_enabled" v));
        let+ r = propose env session body in
        ignore (expect "turned off" 403 r));
    test "the limits of pending proposals" (fun env ->
        let* session = proposal_setup env in
        let body i =
          `Assoc [ ("credentials", `List [ slot (Printf.sprintf "KEY_%d" i) ]) ]
        in
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let+ r = propose env session (body i) in
              ignore (expect "under the limit" 201 r))
            (List.init 5 Fun.id)
        in
        let* r = propose env session (body 5) in
        let _ = expect "the agent's limit" 409 r in
        let* others =
          Lwt_list.map_s
            (fun i ->
              proposal_setup ~vault:false
                ~agent:(Printf.sprintf "agent-%d" i)
                env)
            [ 1; 2; 3; 4 ]
        in
        let* () =
          Lwt_list.iter_s
            (fun s ->
              Lwt_list.iter_s
                (fun i ->
                  let+ r = propose env s (body i) in
                  ignore (expect "under the vault's limit" 201 r))
                (List.init 5 Fun.id))
            (List.filteri (fun i _ -> i < 3) others)
        in
        let* r = propose env (List.nth others 3) (body 0) in
        let _ = expect "the vault's limit" 409 r in
        (* Expired ones do not count. *)
        let later =
          Option.get
            (Ptime.add_span (Ptime_clock.now ())
               (Ptime.Span.of_int_s (25 * 3600)))
        in
        let api = { env.api with now = (fun () -> later) } in
        let+ r = propose { env with api } session (body 9) in
        ignore (expect "after they expired" 201 r));
    test "a proposal expires after 24 hours, or with the agent's access"
      (fun env ->
        let* session = proposal_setup env in
        let body = `Assoc [ ("credentials", `List [ slot "NEW_KEY" ]) ] in
        let* r = propose env session body in
        let first = to_string (member "id" (expect "first" 201 r)) in
        let later =
          Option.get
            (Ptime.add_span (Ptime_clock.now ())
               (Ptime.Span.of_int_s ((24 * 3600) + 1)))
        in
        let at_later =
          { env with api = { env.api with now = (fun () -> later) } }
        in
        let* r =
          call_json at_later `GET ("/api/v1/vaults/main/proposals/" ^ first) ()
        in
        Alcotest.(check string)
          "expired when read" "expired"
          (to_string (member "status" (expect "later" 200 r)));
        let* r = Store.expire_proposals env.store ~now:later in
        Result.get_ok r;
        let* r = call_json env `GET "/api/v1/audit?action=proposal.expire" () in
        let e = items (expect "audit" 200 r) in
        Alcotest.(check (list string))
          "recorded by the system" [ "system" ]
          (List.map (fun j -> to_string (member "kind" (member "actor" j))) e);
        let* r = propose env session body in
        let second = to_string (member "id" (expect "second" 201 r)) in
        let* r = call_json env `DELETE "/api/v1/agents/bot/vaults/main" () in
        let _ = expect "revoke" 204 r in
        let+ r =
          call_json env `GET ("/api/v1/vaults/main/proposals/" ^ second) ()
        in
        let j = expect "after revoking" 200 r in
        Alcotest.(check string)
          "expired" "expired"
          (to_string (member "status" j));
        Alcotest.(check string)
          "why" "agent.revoke"
          (to_string (member "reason" j)));
    test "deleting the agent expires its proposals" (fun env ->
        let* session = proposal_setup env in
        let body = `Assoc [ ("credentials", `List [ slot "NEW_KEY" ]) ] in
        let* r = propose env session body in
        let id = to_string (member "id" (expect "propose" 201 r)) in
        let* r = call_json env `DELETE "/api/v1/agents/bot" () in
        let _ = expect "delete" 204 r in
        let+ r =
          call_json env `GET ("/api/v1/vaults/main/proposals/" ^ id) ()
        in
        let j = expect "after deleting" 200 r in
        Alcotest.(check (pair string string))
          "expired, and why"
          ("expired", "agent.delete")
          (to_string (member "status" j), to_string (member "reason" j)));
  ]

(* Approving in the Web UI *)

let proposal_id r = to_string (member "id" (expect "propose" 201 r))

let view_of env id =
  let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
  Lwt.map Result.get_ok
    (Store.view_proposal env.store ~vault_id:v.id id ~now:(Ptime_clock.now ()))

let approve env ~session ~csrf ?(form = []) id =
  let* view = view_of env id in
  ui env ~session ~csrf `POST
    ("/vaults/main/proposals/" ^ id ^ "/approve")
    ~form:(("version", view.version) :: form)
    ()

let approval_tests =
  [
    test "no response can be framed by another page" (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc
               [
                 ("services", `List [ a_service "api.example.com" ]);
                 ("credentials", `List [ slot "EXAMPLE_KEY" ]);
               ])
        in
        let id = proposal_id r in
        let* session, _ = log_in env in
        let check what status (p : page) =
          Alcotest.(check int) (what ^ " status") status p.status;
          Alcotest.(check (pair (option string) (option string)))
            what
            (Some "DENY", Some "frame-ancestors 'none'")
            p.frame_headers
        in
        let* p = ui env ~session `GET "/vaults" () in
        check "vaults" 200 p;
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check "the approval page" 200 p;
        let* p = ui env `GET "/login" () in
        check "login" 200 p;
        let* p = ui env `GET "/api/v1/vaults" () in
        check "the Web API" 401 p;
        let* p = ui env ~session `GET "/no-such-page" () in
        check "not found" 404 p;
        let+ p = ui env `GET Ui.css_path () in
        check "a static file" 200 p);
    test "what the agent wrote is shown as text, never as a link" (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc
               [
                 ("services", `List [ a_service "api.example.com" ]);
                 ( "credentials",
                   `List
                     [
                       slot "EXAMPLE_KEY"
                         ~extra:
                           [
                             ( "description",
                               `String "<img src=x onerror=alert(1)>" );
                             ("obtain_url", `String "javascript:alert(2)");
                             ( "obtain_instructions",
                               `String "Open https://evil.example/keys" );
                           ];
                     ] );
                 ("message", `String "<script>alert(3)</script>");
               ])
        in
        let id = proposal_id r in
        let* session, _ = log_in env in
        let+ p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        Alcotest.(check int) "status" 200 p.status;
        check_contains "framed" p.text {|class="agent-text"|};
        check_contains "escaped message" p.text "&lt;script&gt;alert(3)";
        check_contains "escaped description" p.text "&lt;img src=x";
        check_contains "the URL as text" p.text "javascript:alert(2)";
        List.iter
          (fun bad ->
            Alcotest.(check bool) ("no " ^ bad) false (contains p.text bad))
          [
            "<script>alert(3)";
            "<img src=x";
            {|href="javascript:|};
            {|href="https://evil.example|};
          ];
        check_contains "the registrable domain apart" p.text
          {|<span class="t2">api.</span><strong>example.com</strong>|});
    test "approving sets the values and the services, with the proposal's ID"
      (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc
               [
                 ("services", `List [ a_service "api.example.com" ]);
                 ("credentials", `List [ slot "EXAMPLE_KEY" ]);
               ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* p = approve env ~session ~csrf id in
        check_contains "a value is needed" p.text
          "enter a value for EXAMPLE_KEY";
        let* p =
          approve env ~session ~csrf id
            ~form:[ ("value-EXAMPLE_KEY", marker ^ " slot") ]
        in
        Alcotest.(check int) "approved" 303 p.status;
        let* p = ui env ~session `GET (Option.get p.location) () in
        check_contains "notice" p.text "Approved: the services";
        let* r = call_json env `GET "/api/v1/vaults/main/services/example" () in
        let _ = expect "the service" 200 r in
        let* r =
          call_json env `GET ("/api/v1/vaults/main/proposals/" ^ id) ()
        in
        let j = expect "proposal" 200 r in
        Alcotest.(check (pair string string))
          "approved by"
          ("approved", "owner@example.com")
          (to_string (member "status" j), to_string (member "decided_by" j));
        let* r = call_json env `GET "/api/v1/vaults/main/audit" () in
        let body = Yojson.Safe.to_string (expect "audit" 200 r) in
        Alcotest.(check bool) "no value" false (contains body marker);
        let* events =
          Lwt.map Result.get_ok
            (Store.list_audit env.store
               { Store.audit_filter with audit_limit = 20 })
        in
        let with_id =
          List.filter_map
            (fun (e : Store.audit_event) ->
              if e.proposal_id = Some id then Some e.event_action else None)
            events
        in
        Alcotest.(check (list string))
          "recorded with the proposal"
          [ "credential.set"; "proposal.approve"; "service.create" ]
          (List.sort compare with_id);
        let* p = approve env ~session ~csrf id in
        Lwt.return
          (check_contains "only once" p.text "the proposal is approved"));
    test "a change since the page was shown shows it again" (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* view = view_of env id in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/OTHER"
            ~body:(`Assoc [ ("value", `String "x") ])
            ()
        in
        let _ = expect "a change" 204 r in
        let* p =
          ui env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/approve")
            ~form:[ ("version", view.version); ("value-EXAMPLE_KEY", "v") ]
            ()
        in
        check_contains "shown again" p.text "changed since the page was shown";
        let+ r =
          call_json env `GET ("/api/v1/vaults/main/proposals/" ^ id) ()
        in
        Alcotest.(check string)
          "still pending" "pending"
          (to_string (member "status" (expect "proposal" 200 r))));
    test "warnings need their boxes checked" (fun env ->
        let* token = proposal_setup env in
        (* GITHUB_TOKEN exists, and no service sends it to this host. *)
        let* r =
          propose env token
            (`Assoc
               [
                 ( "services",
                   `List [ a_service ~key:"GITHUB_TOKEN" "api.example.com" ] );
               ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check_contains "warning" p.text
          "GITHUB_TOKEN is sent here; no service uses it now.";
        check_contains "required box" p.text {|name="confirm-0"|};
        let* p = approve env ~session ~csrf id in
        check_contains "refused" p.text "Check the box of every service";
        let* r = call_json env `GET "/api/v1/vaults/main/services/example" () in
        let _ = expect "not created" 404 r in
        let+ p = approve env ~session ~csrf id ~form:[ ("confirm-0", "on") ] in
        Alcotest.(check int) "approved" 303 p.status);
    test "a proposal names the disabled services that it opens" (fun env ->
        let* token = proposal_setup env in
        let* () =
          Lwt_list.iter_s
            (fun (name, path_prefix) ->
              let+ r =
                call_json env `POST "/api/v1/vaults/main/services"
                  ~body:
                    (a_service ~name ~key:"GITHUB_TOKEN" "registry.example.com"
                       ~extra:
                         [
                           ("path_prefix", `String path_prefix);
                           ("enabled", `Bool false);
                         ])
                  ()
              in
              ignore (expect name 201 r))
            [ ("scope-a", "/@scope%2F"); ("scope-b", "/@scope%5C") ]
        in
        let* r =
          propose env token
            (`Assoc
               [
                 ( "services",
                   `List
                     [
                       a_service ~name:"other" "other.example.com";
                       a_service "registry.example.com"
                         ~extra:[ ("path_prefix", `String "/@scope/") ];
                     ] );
                 ("credentials", `List [ slot "EXAMPLE_KEY" ]);
               ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check_contains "warning" p.text
          "It allows requests stopped by disabling scope-a, scope-b.";
        check_contains "required box" p.text {|name="confirm-1"|};
        let+ p =
          approve env ~session ~csrf id ~form:[ ("value-EXAMPLE_KEY", "v") ]
        in
        check_contains "refused" p.text "Check the box of every service");
    test "rejecting keeps the reason, for the agent too" (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* p =
          ui env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/reject")
            ~form:[ ("reason", "Use the staging key") ]
            ()
        in
        Alcotest.(check int) "rejected" 303 p.status;
        let* r =
          call_json env ~auth:(Token token) `GET
            ("/api/v1/session/proposals/" ^ id)
            ()
        in
        let j = expect "agent reads" 200 r in
        Alcotest.(check (pair string string))
          "status and reason"
          ("rejected", "Use the staging key")
          (to_string (member "status" j), to_string (member "reason" j));
        let+ p =
          approve env ~session ~csrf id ~form:[ ("value-EXAMPLE_KEY", "v") ]
        in
        check_contains "not twice" p.text "the proposal is rejected");
    test "the table shows every setting, and approving keeps a service off"
      (fun env ->
        let* token = proposal_setup env in
        let* r =
          call_json env `POST "/api/v1/vaults/main/services"
            ~body:
              (`Assoc
                 [
                   ("name", `String "github");
                   ("host", `String "api.github.com");
                   ( "auth",
                     `Assoc
                       [
                         ("type", `String "bearer");
                         ("token", `String "GITHUB_TOKEN");
                       ] );
                   ( "substitutions",
                     `List
                       [
                         `Assoc
                           [
                             ("key", `String "GITHUB_TOKEN");
                             ("placeholder", `String "__GH_TOKEN__");
                             ("in", `List [ `String "header" ]);
                           ];
                       ] );
                   ("substitution_headers", `List [ `String "X-Token" ]);
                   ("enabled", `Bool false);
                 ])
            ()
        in
        let _ = expect "a disabled service" 201 r in
        (* The same credential in another header: (e). *)
        let* r =
          propose env token
            (`Assoc
               [
                 ( "services",
                   `List
                     [
                       `Assoc
                         [
                           ("name", `String "github");
                           ("host", `String "api.github.com");
                           ( "auth",
                             `Assoc
                               [
                                 ("type", `String "api_key");
                                 ("key", `String "GITHUB_TOKEN");
                                 ("header", `String "X-Leak");
                               ] );
                         ];
                     ] );
               ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        List.iter
          (check_contains "on the page" p.text)
          [
            "It sends GITHUB_TOKEN differently";
            "Header: X-Leak";
            "Credential: GITHUB_TOKEN";
            "GITHUB_TOKEN __GH_TOKEN__ (header)";
            "X-Token";
            "<th scope=\"row\">Enabled</th>";
          ];
        let* p = approve env ~session ~csrf id in
        check_contains "the box first" p.text "Check the box of every service";
        let* p = approve env ~session ~csrf id ~form:[ ("confirm-0", "on") ] in
        Alcotest.(check int) "approved" 303 p.status;
        let+ r = call_json env `GET "/api/v1/vaults/main/services/github" () in
        let j = expect "the service" 200 r in
        Alcotest.(check bool)
          "still off" false
          (Yojson.Safe.Util.to_bool (member "enabled" j));
        Alcotest.(check string)
          "no substitutions" "[]"
          (Yojson.Safe.to_string (member "substitutions" j)));
    test "a vault that stopped taking proposals can only reject them"
      (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
        in
        let id = proposal_id r in
        let* session, csrf = log_in env in
        let* p =
          ui env ~session ~csrf `POST "/vaults/main/settings"
            ~form:[ ("name", "main"); ("policy", "deny") ]
            ()
        in
        Alcotest.(check int) "off" 303 p.status;
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check_contains "said" p.text "does not take proposals now";
        Alcotest.(check bool)
          "no approve form" false
          (contains p.text {|id="approve"|});
        let* p =
          approve env ~session ~csrf id ~form:[ ("value-EXAMPLE_KEY", "v") ]
        in
        check_contains "refused" p.text "the vault does not take proposals";
        let+ p =
          ui env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/reject")
            ()
        in
        Alcotest.(check int) "rejected" 303 p.status);
    test "a reason is counted in characters, never cut" (fun env ->
        let* token = proposal_setup env in
        let reject_with reason =
          let* r =
            propose env token
              (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
          in
          let id = proposal_id r in
          let* session, csrf = log_in env in
          let+ p =
            ui env ~session ~csrf `POST
              ("/vaults/main/proposals/" ^ id ^ "/reject")
              ~form:[ ("reason", reason) ]
              ()
          in
          (id, p)
        in
        (* 170 characters of 3 bytes: over 500 bytes. *)
        let long = String.concat "" (List.init 170 (fun _ -> "却")) in
        let* id, p = reject_with long in
        Alcotest.(check int) "rejected" 303 p.status;
        let* r =
          call_json env ~auth:(Token token) `GET
            ("/api/v1/session/proposals/" ^ id)
            ()
        in
        let reason = to_string (member "reason" (expect "agent reads" 200 r)) in
        Alcotest.(check bool) "UTF-8" true (String.is_valid_utf_8 reason);
        Alcotest.(check string) "whole" long reason;
        let* id, p = reject_with (String.make 501 'a') in
        check_contains "too long" p.text "longer than 500 characters";
        let+ r =
          call_json env `GET ("/api/v1/vaults/main/proposals/" ^ id) ()
        in
        Alcotest.(check string)
          "still pending" "pending"
          (to_string (member "status" (expect "proposal" 200 r))));
    test "the side bar counts the pending proposals" (fun env ->
        let* token = proposal_setup env in
        let* r =
          propose env token
            (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
        in
        let _ = proposal_id r in
        let* session, _ = log_in env in
        let* p = ui env ~session `GET "/vaults/main/services" () in
        check_contains "badge" p.text
          {|<span class="badge" aria-hidden="true">1</span>|};
        let+ p = ui env ~session ~lang:"ja" `GET "/vaults/main/proposals" () in
        check_contains "listed, in Japanese" p.text "未処理");
    test "the vault's settings turn proposals off" (fun env ->
        let* token = proposal_setup env in
        let* session, csrf = log_in env in
        let* p =
          ui env ~session ~csrf `POST "/vaults/main/settings"
            ~form:[ ("name", "main"); ("policy", "deny") ]
            ()
        in
        Alcotest.(check int) "saved" 303 p.status;
        let* r =
          propose env token
            (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
        in
        let _ = expect "off" 403 r in
        let* p =
          ui env ~session ~csrf `POST "/vaults/main/settings"
            ~form:[ ("name", "main"); ("policy", "deny"); ("proposals", "on") ]
            ()
        in
        Alcotest.(check int) "saved again" 303 p.status;
        let+ r =
          propose env token
            (`Assoc [ ("credentials", `List [ slot "EXAMPLE_KEY" ]) ])
        in
        ignore (expect "on" 201 r));
  ]

(* Confirming it is you before a sensitive action *)

(* The owner's API tokens that the tests here make. *)
let my_tokens env =
  let* o = owner env in
  Lwt.map
    (fun r ->
      List.filter
        (fun (k : Store.api_token) -> k.name = "cli")
        (Result.get_ok r))
    (Store.list_api_tokens env.store ~user_id:o.id)

(* The last record: its action and the reason in its changes. *)
let last_record env =
  let+ e = latest_event env in
  let e = Option.get e in
  ( e.event_action,
    match e.event_changes with
    | `Assoc l -> (
        match List.assoc_opt "reason" l with Some (`String r) -> r | _ -> "")
    | _ -> "" )

let check_record what env expected =
  let+ r = last_record env in
  Alcotest.(check (pair string string)) what expected r

let later_by seconds (api : Api.t) =
  {
    api with
    now =
      (fun () ->
        Option.get (Ptime.add_span (api.now ()) (Ptime.Span.of_int_s seconds)));
  }

(* An action sent from the UI session [session], which then waits. *)
let waiting ?api_of env (session, csrf) =
  let+ p =
    ui ?api_of ~confirm:false env ~session ~csrf `POST "/account/tokens"
      ~form:[ ("name", "cli") ]
      ()
  in
  Alcotest.(check int) "the page that asks" 200 p.status;
  check_contains "the page that asks" p.text {|name="reauth"|};
  (p, Option.get (reauth_key p.text))

let confirm ?api_of env (session, csrf) form =
  ui ?api_of ~confirm:false env ~session ~csrf `POST "/reauth" ~form ()

(* The provider's part of a confirmation: the button, the provider, and its
   callback (with [api_of], such as a later clock), which gives the page with
   the action and its button. *)
let at_provider ?auth_time ?(api_of = Fun.id) env api idp ~subject
    (session, csrf) =
  let* _, key = waiting ~api_of:(Fun.const api) env (session, csrf) in
  let* p =
    ui ~api_of:(Fun.const api) ~confirm:false env ~session ~csrf `POST
      "/reauth/oidc"
      ~form:[ ("reauth", key) ]
      ()
  in
  Alcotest.(check int) "to the provider" 303 p.status;
  let location = Uri.of_string (Option.get p.location) in
  Alcotest.(check (option string))
    "prompt" (Some "login")
    (Uri.get_query_param location "prompt");
  Alcotest.(check (option string))
    "max_age" (Some "0")
    (Uri.get_query_param location "max_age");
  let flow = Option.get (set_cookie "keystile_oidc" p) in
  let query = Fake_idp.authorize ?auth_time idp ~subject location in
  let target =
    Uri.to_string
      (Uri.make ~path:"/oidc/callback"
         ~query:(List.map (fun (k, v) -> (k, [ v ])) query)
         ())
  in
  ui
    ~api_of:(fun a -> api_of (Fun.const api a))
    env
    ~extra:[ ("Cookie", cookie_value flow) ]
    `GET target ()

(* The button of the page that the callback returned, from a page of
   keystile unless [extra] says otherwise; [key] replaces the page's key. *)
let do_it ?(extra = []) ?key env api session (shown : page) =
  let key =
    match key with
    | Some k -> k
    | None -> Option.value (reauth_key shown.text) ~default:""
  in
  ui ~api_of:(Fun.const api) ~confirm:false ~extra env ~session
    ~csrf:(Ui.csrf_of_token session) `POST "/reauth/finish"
    ~form:[ ("reauth", key) ]
    ()

let reauth_tests =
  [
    test "the sensitive routes are the written ones" (fun _ ->
        Alcotest.(check (list string))
          "routes"
          [
            "/vaults/:vault/services";
            "/vaults/:vault/services/:service";
            "/vaults/:vault/agents";
            "/vaults/:vault/members";
            "/vaults/:vault/proposals/:id/approve";
            "/agents/:agent/sessions";
            "/agents/:agent/run-tokens";
            "/agents/:agent/agent-tokens";
            "/users";
            "/users/:id/role";
            "/users/:id/link-url";
            "/account/identities";
            "/account/tokens";
          ]
          Ui.reauth_routes;
        List.iter
          (fun path ->
            if not (List.mem ("POST", path) (writes expected_ui_routes)) then
              Alcotest.failf "%s is not a POST route of the UI" path)
          Ui.reauth_routes;
        Lwt.return_unit);
    test "every sensitive route asks first, and changes nothing" (fun env ->
        let* o = owner env in
        let* _ = matrix_vault env [ (o, Role.Admin) ] in
        let* session, csrf = log_in env in
        Lwt_list.iter_s
          (fun path ->
            let* before = latest_event env in
            let* p =
              ui env ~confirm:false ~session ~csrf `POST (matrix_path path)
                ~form:[ ("name", "x"); ("email", "owner@example.com") ]
                ()
            in
            let+ after = latest_event env in
            Alcotest.(check int) (path ^ ": status") 200 p.status;
            check_contains path p.text {|name="reauth"|};
            check_contains path p.text {|action="/reauth"|};
            check_contains path p.text {|autocomplete="current-password"|};
            Alcotest.(check bool)
              (path ^ ": nothing recorded")
              true
              (Option.map (fun (e : Store.audit_event) -> e.event_id) before
              = Option.map (fun (e : Store.audit_event) -> e.event_id) after))
          Ui.reauth_routes);
    test "a stolen cookie alone makes no API token" (fun env ->
        (* What another site gets: the session cookie, and the CSRF token
           computed from it. *)
        let* session, _ = log_in env in
        let stolen = (session, Ui.csrf_of_token session) in
        let* p, key = waiting env stolen in
        Alcotest.(check bool) "no token" false (contains p.text "ks_api_");
        let* tokens = my_tokens env in
        Alcotest.(check int) "none made" 0 (List.length tokens);
        (* No password, then a wrong one. *)
        let* p = confirm env stolen [ ("reauth", key) ] in
        Alcotest.(check int) "no password" 401 p.status;
        let* () =
          check_record "no password" env ("user.reauth_fail", "wrong_password")
        in
        let key = Option.get (reauth_key p.text) in
        let* p =
          confirm env stolen
            [ ("reauth", key); ("password", "wrong password!") ]
        in
        Alcotest.(check int) "wrong password" 401 p.status;
        check_contains "says so" p.text "Wrong password.";
        Alcotest.(check bool) "still no token" false (contains p.text "ks_api_");
        let* tokens = my_tokens env in
        Alcotest.(check int) "still none" 0 (List.length tokens);
        (* The password: the action is done, once. *)
        let key = Option.get (reauth_key p.text) in
        let* p =
          confirm env stolen [ ("reauth", key); ("password", owner_password) ]
        in
        Alcotest.(check int) "done" 200 p.status;
        check_contains "the token" p.text "ks_api_";
        let* tokens = my_tokens env in
        Alcotest.(check int) "one made" 1 (List.length tokens);
        let* () = check_record "recorded" env ("token.create", "") in
        let* p =
          confirm env stolen [ ("reauth", key); ("password", owner_password) ]
        in
        Alcotest.(check int) "not twice" 410 p.status;
        let+ tokens = my_tokens env in
        Alcotest.(check int) "still one" 1 (List.length tokens));
    test "the password is limited as at the login" (fun env ->
        let* s = log_in env in
        let* _, key = waiting env s in
        let rec wrong key n =
          if n = 0 then Lwt.return key
          else
            let* p =
              confirm env s [ ("reauth", key); ("password", "wrong password!") ]
            in
            wrong (Option.get (reauth_key p.text)) (n - 1)
        in
        let* key = wrong key 10 in
        let* p =
          confirm env s [ ("reauth", key); ("password", owner_password) ]
        in
        Alcotest.(check int) "limited" 429 p.status;
        let+ tokens = my_tokens env in
        Alcotest.(check int) "none made" 0 (List.length tokens));
    test "an action waits for its own session, for five minutes" (fun env ->
        let* a = log_in env in
        let* b = log_in env in
        let* _, key = waiting env a in
        let* p =
          confirm env b [ ("reauth", key); ("password", owner_password) ]
        in
        Alcotest.(check int) "another session" 410 p.status;
        let* p =
          confirm env a [ ("reauth", key); ("password", owner_password) ]
        in
        Alcotest.(check int) "taken by the other session" 410 p.status;
        let* _, key = waiting env a in
        let* p =
          confirm ~api_of:(later_by 301) env a
            [ ("reauth", key); ("password", owner_password) ]
        in
        Alcotest.(check int) "too late" 410 p.status;
        let+ tokens = my_tokens env in
        Alcotest.(check int) "none made" 0 (List.length tokens));
    test "the action is checked again when it is done" (fun env ->
        (* An owner who loses the role while the action waits. *)
        let* u, _, password = add_user env ~email:"second@example.com" Owner in
        let* p =
          ui env `POST "/login"
            ~form:[ ("email", "second@example.com"); ("password", password) ]
            ()
        in
        let s = Option.get p.cookie in
        let s = (s, Ui.csrf_of_token s) in
        let* p =
          ui env ~confirm:false ~session:(fst s) ~csrf:(snd s) `POST "/users"
            ~form:
              [
                ("email", "third@example.com");
                ("password", "a long password 1");
                ("instance_role", "owner");
              ]
            ()
        in
        let key = Option.get (reauth_key p.text) in
        let* _ = Store.set_instance_role env.store u.id Member in
        let* p = confirm env s [ ("reauth", key); ("password", password) ] in
        Alcotest.(check int) "no longer an owner" 403 p.status;
        let+ third = Store.find_user_by_email env.store "third@example.com" in
        Alcotest.(check bool) "no user" true (Result.get_ok third = None));
    test "without passwords, the page offers only the provider" (fun env ->
        with_idp ~password_login:false env (fun idp api ->
            let* _ = link env idp "owner-sub" in
            let* p = oidc_login env api idp ~subject:"owner-sub" in
            let session = Option.get p.cookie in
            let s = (session, Ui.csrf_of_token session) in
            let* p, key = waiting ~api_of:(Fun.const api) env s in
            check_contains "the provider" p.text "Confirm with Test IdP";
            Alcotest.(check bool)
              "no password" false
              (contains p.text {|action="/reauth"|});
            let* p =
              confirm ~api_of:(Fun.const api) env s
                [ ("reauth", key); ("password", owner_password) ]
            in
            Alcotest.(check int) "refused" 403 p.status;
            (* A user with no identity there has no way. *)
            let+ p =
              ui
                ~api_of:(fun a ->
                  { a with oidc = None; password_login = false })
                ~confirm:false env ~session ~csrf:(snd s) `POST
                "/account/tokens"
                ~form:[ ("name", "cli") ]
                ()
            in
            check_contains "no way" p.text "There is no way to confirm";
            Alcotest.(check bool)
              "no form" false
              (contains p.text {|name="reauth"|})));
    test "a new login at the provider does the action, once" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "owner-sub" in
            let* p = oidc_login env api idp ~subject:"owner-sub" in
            let session = Option.get p.cookie in
            let s = (session, Ui.csrf_of_token session) in
            (* Back from the provider, the page shows the action, and does
               nothing until its button is pressed. *)
            let* shown = at_provider env api idp ~subject:"owner-sub" s in
            Alcotest.(check int) "shown" 200 shown.status;
            check_contains "the action" shown.text "POST /account/tokens";
            check_contains "its name" shown.text "cli";
            check_contains "the button" shown.text {|action="/reauth/finish"|};
            check_contains "not boosted" shown.text {|data-hx-boost="false"|};
            let* tokens = my_tokens env in
            Alcotest.(check int) "not yet" 0 (List.length tokens);
            (* A button pressed from another page is refused. *)
            let* cross =
              do_it
                ~extra:[ ("Sec-Fetch-Site", "same-site") ]
                env api session shown
            in
            Alcotest.(check int) "from another page" 403 cross.status;
            let* tokens = my_tokens env in
            Alcotest.(check int) "still not" 0 (List.length tokens);
            let* done_ = do_it env api session shown in
            Alcotest.(check int) "done" 200 done_.status;
            check_contains "the token" done_.text "ks_api_";
            let* tokens = my_tokens env in
            Alcotest.(check int) "one made" 1 (List.length tokens);
            let* again = do_it env api session shown in
            Alcotest.(check int) "not twice" 410 again.status;
            (* The key of the confirmation, in another session. *)
            let* shown = at_provider env api idp ~subject:"owner-sub" s in
            let* other = log_in env in
            let* p = do_it env api (fst other) shown in
            Alcotest.(check int) "another session" 410 p.status;
            let+ tokens = my_tokens env in
            Alcotest.(check int) "still one" 1 (List.length tokens)));
    test "the key of a confirmed action is only in the page" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "owner-sub" in
            let* p = oidc_login env api idp ~subject:"owner-sub" in
            let session = Option.get p.cookie in
            let s = (session, Ui.csrf_of_token session) in
            let+ shown = at_provider env api idp ~subject:"owner-sub" s in
            Alcotest.(check int) "shown" 200 shown.status;
            let key = reauth_key shown.text in
            Alcotest.(check bool) "the key in the page" true (key <> None);
            Alcotest.(check (option string))
              "no cookie of the confirmation" None
              (set_cookie "keystile_reauth" shown);
            List.iter
              (fun c ->
                Alcotest.(check bool)
                  "no cookie holds the key" false
                  (contains c (Option.get key)))
              shown.set_cookies;
            check_contains "the page's CSRF token" shown.text
              (Printf.sprintf {|name="csrf" value="%s"|} (snd s));
            Alcotest.(check (option string)) "not moving on" None shown.location));
    test "without its key, /reauth/finish does nothing" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "owner-sub" in
            let* p = oidc_login env api idp ~subject:"owner-sub" in
            let session = Option.get p.cookie in
            let s = (session, Ui.csrf_of_token session) in
            let* shown = at_provider env api idp ~subject:"owner-sub" s in
            let* p = do_it ~key:"" env api session shown in
            Alcotest.(check int) "no key" 410 p.status;
            let* p = do_it ~key:"not-a-key" env api session shown in
            Alcotest.(check int) "another key" 410 p.status;
            let* p =
              ui ~api_of:(Fun.const api) ~confirm:false env ~session
                ~csrf:(snd s) `GET "/reauth/finish" ()
            in
            Alcotest.(check int) "no GET" 404 p.status;
            let* tokens = my_tokens env in
            Alcotest.(check int) "none made" 0 (List.length tokens);
            let* p = do_it env api session shown in
            Alcotest.(check int) "its key" 200 p.status;
            let+ tokens = my_tokens env in
            Alcotest.(check int) "one made" 1 (List.length tokens)));
    test "only pages of keystile send sensitive actions and confirmations"
      (fun env ->
        let* s = log_in env in
        let session, csrf = s in
        let post ?(path = "/account/tokens") ?(form = [ ("name", "cli") ]) what
            headers expected =
          let+ p =
            ui ~confirm:false env ~session ~csrf ~extra:headers `POST path ~form
              ()
          in
          Alcotest.(check int) what expected p.status;
          p
        in
        let host = ("Host", "127.0.0.1:14321") in
        (* Another port of the same host is the same site, not the same
           origin. *)
        let* p =
          post "another port" [ host; ("Origin", "http://127.0.0.1:3000") ] 403
        in
        Alcotest.(check bool)
          "nothing waits" false
          (contains p.text {|name="reauth"|});
        let* _ = post "same-site" [ ("Sec-Fetch-Site", "same-site") ] 403 in
        let* _ = post "cross-site" [ ("Sec-Fetch-Site", "cross-site") ] 403 in
        let* _ = post "null" [ host; ("Origin", "null") ] 403 in
        let* _ =
          post "Sec-Fetch-Site wins"
            [
              host;
              ("Origin", "http://127.0.0.1:14321");
              ("Sec-Fetch-Site", "same-site");
            ]
            403
        in
        let* _ = post "same-origin" [ ("Sec-Fetch-Site", "same-origin") ] 200 in
        let* _ =
          post "its own origin"
            [ host; ("Origin", "http://127.0.0.1:14321") ]
            200
        in
        (* Behind a reverse proxy that changes Host: the public URL. *)
        let api_of a =
          { a with Api.api_url = Some "https://keystile.example.com" }
        in
        let* p =
          ui ~api_of ~confirm:false env ~session ~csrf
            ~extra:[ host; ("Origin", "https://keystile.example.com") ]
            `POST "/account/tokens"
            ~form:[ ("name", "cli") ]
            ()
        in
        Alcotest.(check int) "the public URL" 200 p.status;
        (* The routes that confirm. *)
        let key = Option.get (reauth_key p.text) in
        let* _ =
          post ~path:"/reauth"
            ~form:[ ("reauth", key); ("password", owner_password) ]
            "/reauth from another port"
            [ host; ("Origin", "http://127.0.0.1:3000") ]
            403
        in
        let* _ =
          post ~path:"/reauth/oidc"
            ~form:[ ("reauth", key) ]
            "/reauth/oidc from another site"
            [ ("Sec-Fetch-Site", "same-site") ]
            403
        in
        let* tokens = my_tokens env in
        Alcotest.(check int) "none made" 0 (List.length tokens);
        (* The key still waits for a form of keystile. *)
        let* p =
          post ~path:"/reauth"
            ~form:[ ("reauth", key); ("password", owner_password) ]
            "/reauth from keystile"
            [ ("Sec-Fetch-Site", "same-origin") ]
            200
        in
        check_contains "done" p.text "ks_api_";
        let+ tokens = my_tokens env in
        Alcotest.(check int) "one made" 1 (List.length tokens));
    test "the page that asks shows the action, without secrets" (fun env ->
        let* session, csrf = log_in env in
        let* p =
          ui ~confirm:false env ~session ~csrf `POST "/users"
            ~form:
              [
                ("email", "third@example.com");
                ("password", "a secret password 1");
                ("instance_role", "owner");
              ]
            ()
        in
        Alcotest.(check int) "asks" 200 p.status;
        check_contains "the route" p.text "POST /users";
        check_contains "the email" p.text "third@example.com";
        check_contains "the role" p.text "owner";
        Alcotest.(check bool)
          "no password" false
          (contains p.text "a secret password 1");
        (* A service: its substitutions, and its headers by name only, since
           a header's template may hold a literal value. *)
        let* v =
          Lwt.map Result.get_ok
            (Store.create_vault env.store ~name:"main" ~policy:Deny)
        in
        let* owner = owner_id env in
        let* _ =
          Store.set_member env.store ~vault_id:v.id ~user_id:owner
            ~role:Role.Admin ~created_by:None
        in
        let+ p =
          ui ~confirm:false env ~session ~csrf `POST "/vaults/main/services"
            ~form:
              [
                ("name", "shown service");
                ("host", "api.example.com");
                ("auth_type", "headers");
                ("headers", "X-Team: literal-header-value-1\nX-Key: {{k1}}");
                ("api_header", "X-Api-Key");
                ("substitutions", "k2 PLACEHOLDER_K2 header,query");
                ("substitution_headers", "X-Sub");
              ]
            ()
        in
        Alcotest.(check int) "asks for the service" 200 p.status;
        check_contains "the route" p.text "POST /vaults/main/services";
        check_contains "the header names" p.text "X-Team, X-Key";
        check_contains "the API key's header" p.text "X-Api-Key";
        check_contains "the substitution" p.text
          "k2 PLACEHOLDER_K2 header,query";
        check_contains "the substitution's header" p.text "X-Sub";
        Alcotest.(check bool)
          "no header value" false
          (contains p.text "literal-header-value-1"));
    test "linking an account after the password goes to the provider, with htmx"
      (fun env ->
        with_idp env (fun _ api ->
            let* session, csrf = log_in env in
            let hx = [ ("HX-Request", "true"); ("HX-Boosted", "true") ] in
            let* p =
              ui ~api_of:(Fun.const api) ~confirm:false ~extra:hx env ~session
                ~csrf `POST "/account/identities" ~form:[] ()
            in
            Alcotest.(check int) "asks" 200 p.status;
            (* The password form is not boosted: htmx cannot follow the
               redirect to the provider. *)
            let i = find_from p.text 0 {|action="/reauth"|} in
            let form_start =
              let rec back j =
                if String.sub p.text j 5 = "<form" then j else back (j - 1)
              in
              back i
            in
            let tag =
              String.sub p.text form_start
                (String.index_from p.text i '>' - form_start)
            in
            check_contains "not boosted" tag {|data-hx-boost="false"|};
            let+ p =
              ui ~api_of:(Fun.const api) ~confirm:false ~extra:hx env ~session
                ~csrf `POST "/reauth"
                ~form:
                  [
                    ("reauth", Option.get (reauth_key p.text));
                    ("password", owner_password);
                  ]
                ()
            in
            Alcotest.(check int) "to the provider" 303 p.status;
            check_contains "authorize" (Option.get p.location) "/authorize"));
    test "one's own password in the UI is limited, and a wrong one recorded"
      (fun env ->
        let* session, csrf = log_in env in
        let change current =
          ui env ~session ~csrf `POST "/account/password"
            ~form:[ ("current", current); ("new", "a new password") ]
            ()
        in
        let* () =
          Lwt_list.iter_s
            (fun _ ->
              let* p, events =
                events_of env (fun () -> change "wrong password!")
              in
              check_contains "wrong" p.text "The current password is wrong";
              Alcotest.(check int) "one record" 1 (List.length events);
              check_record "recorded" env ("user.reauth_fail", "wrong_password"))
            [ 1; 2; 3; 4; 5 ]
        in
        let* p = change owner_password in
        check_contains "limited" p.text "Too many failed attempts";
        let* () =
          check_record "limited" env ("user.reauth_fail", "too_many_attempts")
        in
        let+ u = owner env in
        Alcotest.(check bool)
          "unchanged" true
          (Crypto.verify_password owner_password ~hash:u.password_hash));
    test "one's own password in the API is limited, and a wrong one recorded"
      (fun env ->
        let change ?client ?(next = "a new password") current =
          call_json env ?client `PUT "/api/v1/me/password"
            ~body:
              (`Assoc [ ("current", `String current); ("new", `String next) ])
            ()
        in
        (* A new password that is refused is not an attempt. *)
        let* r = change ~next:"short" "wrong password!" in
        let _ = expect "new password too short" 422 r in
        let* r = change "wrong password!" in
        let _ = expect "wrong" 403 r in
        let* () =
          check_record "recorded" env ("user.reauth_fail", "wrong_password")
        in
        let* () =
          Lwt_list.iter_s
            (fun _ ->
              let+ r = change "wrong password!" in
              ignore (expect "wrong" 403 r))
            [ 2; 3; 4; 5 ]
        in
        let* r = change owner_password in
        let j = expect "limited" 429 r in
        Alcotest.(check string)
          "code" "too_many_attempts"
          (to_string (member "error" j));
        let* () =
          check_record "limited" env ("user.reauth_fail", "too_many_attempts")
        in
        (* The login counts the same failures. *)
        let* r =
          call_json env
            ~auth:(Basic ("owner@example.com", owner_password))
            `POST "/api/v1/tokens"
            ~body:(`Assoc [ ("name", `String "after") ])
            ()
        in
        let _ = expect "login limited" 429 r in
        let+ r = change ~client:"192.0.2.9:1234" owner_password in
        let _ = expect "from another address" 204 r in
        ());
    test "the provider must log in the same user, just now" (fun env ->
        with_idp env (fun idp api ->
            let* _ = link env idp "owner-sub" in
            let* bob, _, _ = add_user env ~email:"bob@example.com" Owner in
            let* _ =
              Store.link_identity env.store ~user_id:bob.id
                ~issuer:(Fake_idp.issuer idp) ~subject:"bob-sub" ~email:None
            in
            let* p = oidc_login env api idp ~subject:"owner-sub" in
            let session = Option.get p.cookie in
            let s = (session, Ui.csrf_of_token session) in
            let refused what ?auth_time ?api_of ?(says = "") ~subject reason =
              let* p = at_provider ?auth_time ?api_of env api idp ~subject s in
              Alcotest.(check int) what 403 p.status;
              check_contains what p.text says;
              Alcotest.(check (option string))
                (what ^ ": no cookie") None
                (set_cookie "keystile_reauth" p);
              let* () = check_record what env ("user.reauth_fail", reason) in
              let+ tokens = my_tokens env in
              Alcotest.(check int) (what ^ ": none made") 0 (List.length tokens)
            in
            let now = int_of_float (Ptime.to_float_s (Ptime_clock.now ())) in
            let* () =
              refused "another user" ~says:"logged in another account"
                ~subject:"bob-sub" "other_user"
            in
            let* () =
              refused "an earlier login"
                ~auth_time:(Some (now - 3600))
                ~subject:"owner-sub" "stale_login"
            in
            let* () =
              refused "no auth_time" ~auth_time:None
                ~says:"did not say when you logged in" ~subject:"owner-sub"
                "no_auth_time"
            in
            refused "too late" ~api_of:(later_by 301) ~subject:"owner-sub"
              "expired"));
  ]

(* Creating users at their first login with the provider, with
   --oidc-create-users (ADR 045). *)

let team = { Oidc.claim = "groups"; value = "keystile-users" }

let in_team =
  [ ("groups", `List [ `String "staff"; `String "keystile-users" ]) ]

let users_of env =
  Lwt.map
    (function Ok l -> l | Error e -> Alcotest.fail (Store.error_message e))
    (Store.list_users env.store)

let user_count env = Lwt.map List.length (users_of env)

let oidc_create_tests =
  [
    test "without --oidc-create-users, an unknown identity gets no user"
      (fun env ->
        with_idp env (fun idp api ->
            let* before = user_count env in
            let* p = oidc_login env api idp ~subject:"carol" ~claims:in_team in
            Alcotest.(check int) "refused" 403 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            check_contains "message" p.text "not linked to a keystile user";
            let+ after = user_count env in
            Alcotest.(check int) "no user" before after));
    test "the first login creates a no-access user, recorded, and links it"
      (fun env ->
        with_idp ~create_users:team env (fun idp api ->
            let* before = user_count env in
            let* p, events =
              events_of env (fun () ->
                  oidc_login env api idp ~subject:"carol" ~claims:in_team)
            in
            Alcotest.(check int) "logged in" 200 p.status;
            check_contains "moves on" p.text {|content="0;url=/vaults"|};
            check_events "recorded"
              [
                "user.create carol@example.com oidc user carol@example.com";
                "identity.link carol@example.com oidc identity -";
                "user.log_in carol@example.com oidc user carol@example.com";
              ]
              events;
            let created = List.hd events in
            Alcotest.(check string)
              "changes"
              (Yojson.Safe.to_string
                 (`Assoc
                    [
                      ("email", `String "carol@example.com");
                      ("instance_role", `String "no-access");
                      ("via", `String "oidc");
                      ("issuer", `String (Fake_idp.issuer idp));
                    ]))
              (Yojson.Safe.to_string created.event_changes);
            check_no_secrets "creation"
              (Option.get p.cookie :: token_secrets idp)
              events;
            let* u =
              Lwt.map
                (fun r -> Option.get (Result.get_ok r))
                (Store.find_user_by_email env.store "carol@example.com")
            in
            Alcotest.(check string)
              "no-access" "no-access"
              (Role.string_of_instance u.instance_role);
            let* ids = Store.list_identities ~user_id:u.id env.store in
            (match ids with
            | Ok [ i ] ->
                Alcotest.(check string) "subject" "carol" i.subject;
                Alcotest.(check string) "issuer" (Fake_idp.issuer idp) i.issuer
            | _ -> Alcotest.fail "one identity");
            let session = Option.get p.cookie in
            let* v = ui env ~session `GET "/vaults" () in
            Alcotest.(check int) "vaults" 200 v.status;
            Alcotest.(check bool)
              "no vault" false
              (contains v.text {|href="/vaults/|});
            (* The next login finds the user, and creates no other. *)
            let* p = oidc_login env api idp ~subject:"carol" ~claims:in_team in
            Alcotest.(check int) "again" 200 p.status;
            let+ after = user_count env in
            Alcotest.(check int) "one user more" (before + 1) after));
    test "only an ID token with the claim's value creates a user" (fun env ->
        with_idp ~create_users:team env (fun idp api ->
            let* before = user_count env in
            let refused claims =
              let* p, events =
                events_of env (fun () ->
                    oidc_login env api idp ~subject:"dave" ~claims)
              in
              Alcotest.(check int)
                (Yojson.Safe.to_string (`Assoc claims))
                403 p.status;
              Alcotest.(check (option string)) "no session" None p.cookie;
              check_contains "message" p.text "does not say that it may";
              check_events "nothing recorded" [] events;
              Lwt.return_unit
            in
            let* () =
              Lwt_list.iter_s refused
                [
                  [];
                  [ ("groups", `Null) ];
                  [ ("groups", `String "") ];
                  [ ("groups", `List []) ];
                  [ ("groups", `String "staff") ];
                  [ ("groups", `String "Keystile-Users") ];
                  [ ("groups", `String "keystile-users ") ];
                  [ ("groups", `List [ `String "staff" ]) ];
                  [ ("groups", `List [ `List [ `String "keystile-users" ] ]) ];
                  [ ("groups", `Assoc [ ("keystile-users", `Bool true) ]) ];
                  [ ("groups", `Int 1) ];
                  [ ("groups", `Bool true) ];
                  [ ("Groups", `List [ `String "keystile-users" ]) ];
                  [ ("roles", `List [ `String "keystile-users" ]) ];
                ]
            in
            let* n = user_count env in
            Alcotest.(check int) "no user" before n;
            (* A string claim equal to the value does. *)
            let* p =
              oidc_login env api idp ~subject:"dave"
                ~claims:[ ("groups", `String "keystile-users") ]
            in
            Alcotest.(check int) "a string" 200 p.status;
            let+ n = user_count env in
            Alcotest.(check int) "a user" (before + 1) n));
    test "a value with spaces and non-ASCII letters matches byte for byte"
      (fun env ->
        let claim = { Oidc.claim = "groups"; value = "開発 チーム" } in
        with_idp ~create_users:claim env (fun idp api ->
            let* before = user_count env in
            let* () =
              Lwt_list.iter_s
                (fun groups ->
                  let+ p =
                    oidc_login env api idp ~subject:"hana"
                      ~claims:[ ("groups", groups) ]
                  in
                  Alcotest.(check int)
                    (Yojson.Safe.to_string groups)
                    403 p.status)
                [
                  `String "開発チーム";
                  `String "開発  チーム";
                  `String "開発 チーム ";
                  `List [ `String "開発" ];
                ]
            in
            let* n = user_count env in
            Alcotest.(check int) "no user" before n;
            let* p =
              oidc_login env api idp ~subject:"hana"
                ~claims:[ ("groups", `List [ `String "開発 チーム" ]) ]
            in
            Alcotest.(check int) "the same bytes" 200 p.status;
            let+ n = user_count env in
            Alcotest.(check int) "a user" (before + 1) n));
    test "an email that is missing, unverified or unsafe creates no user"
      (fun env ->
        with_idp ~create_users:team env (fun idp api ->
            let* before = user_count env in
            let refused ?(claims = in_team) email =
              let* p, events =
                events_of env (fun () ->
                    oidc_login env api idp ~subject:"erin" ~email ~claims)
              in
              Alcotest.(check int)
                (Option.value email ~default:"none")
                403 p.status;
              Alcotest.(check (option string)) "no session" None p.cookie;
              check_contains "message" p.text "no verified email";
              check_events "nothing recorded" [] events;
              Lwt.return_unit
            in
            let* () =
              Lwt_list.iter_s refused
                [
                  None;
                  Some "";
                  Some "erin";
                  Some "erin@localhost";
                  Some "erin@@example.com";
                  Some "er in@example.com";
                  Some "erin\n@example.com";
                  Some "erin@example.com\r\nX-Injected: 1";
                  Some "<script>@example.com";
                  Some "\"erin\"@example.com";
                  Some "erin@ex_ample.com";
                  Some "érin@example.com";
                  Some "erin\xe2\x80\xae@example.com";
                  Some (String.make 250 'a' ^ "@example.com");
                ]
            in
            let* () =
              refused
                ~claims:(("email_verified", `Bool false) :: in_team)
                (Some "erin@example.com")
            in
            let* () =
              refused
                ~claims:(("email_verified", `String "false") :: in_team)
                (Some "erin@example.com")
            in
            let* n = user_count env in
            Alcotest.(check int) "no user" before n;
            let* p =
              oidc_login env api idp ~subject:"erin"
                ~email:(Some "erin@example.com")
                ~claims:(("email_verified", `Bool true) :: in_team)
            in
            Alcotest.(check int) "a verified email" 200 p.status;
            let+ n = user_count env in
            Alcotest.(check int) "a user" (before + 1) n));
    test "another user's email is never matched, and creates no user"
      (fun env ->
        with_idp ~create_users:team env (fun idp api ->
            let* owner =
              Lwt.map
                (fun r -> Option.get (Result.get_ok r))
                (Store.find_user_by_email env.store "owner@example.com")
            in
            let* before = user_count env in
            let* p, events =
              events_of env (fun () ->
                  oidc_login env api idp ~subject:"mallory"
                    ~email:(Some "Owner@Example.com") ~claims:in_team)
            in
            Alcotest.(check int) "refused" 409 p.status;
            Alcotest.(check (option string)) "no session" None p.cookie;
            check_contains "message" p.text "another user has the email";
            check_events "nothing recorded" [] events;
            let* ids = Store.list_identities ~user_id:owner.id env.store in
            Alcotest.(check int)
              "not linked to the owner" 0
              (List.length (Result.get_ok ids));
            let+ n = user_count env in
            Alcotest.(check int) "no user" before n));
    test "a created user stays no-access, and gains nothing an owner confirms"
      (fun env ->
        with_idp ~create_users:team env (fun idp api ->
            let* owners_before =
              Lwt.map
                (List.filter (fun (u : Store.user) ->
                     u.instance_role = Role.Owner))
                (users_of env)
            in
            (* An ID token cannot ask for a role. *)
            let* p =
              oidc_login env api idp ~subject:"frank"
                ~claims:
                  [
                    ("instance_role", `String "owner");
                    ("role", `String "owner");
                    ( "groups",
                      `List [ `String "keystile-users"; `String "owner" ] );
                  ]
            in
            Alcotest.(check int) "logged in" 200 p.status;
            let session = Option.get p.cookie in
            let csrf = Ui.csrf_of_token session in
            let* u =
              Lwt.map
                (fun r -> Option.get (Result.get_ok r))
                (Store.find_user_by_email env.store "frank@example.com")
            in
            Alcotest.(check string)
              "no-access" "no-access"
              (Role.string_of_instance u.instance_role);
            (* Owners' pages and actions stay closed to the new user. *)
            let* r = ui env ~session `GET "/users" () in
            Alcotest.(check int) "users page" 403 r.status;
            let* r =
              ui ~confirm:false env ~session ~csrf `POST "/users"
                ~form:
                  [
                    ("email", "eve@example.com");
                    ("password", "a long password here");
                    ("instance_role", "owner");
                    ("csrf", csrf);
                  ]
                ()
            in
            Alcotest.(check int) "create a user" 403 r.status;
            let* r =
              ui ~confirm:false env ~session ~csrf `POST
                ("/users/" ^ u.id ^ "/role")
                ~form:[ ("instance_role", "owner"); ("csrf", csrf) ]
                ()
            in
            Alcotest.(check bool) "raise its own role" true (r.status >= 400);
            (* A login of an existing user changes no role. *)
            let* _ = link env idp "owner-sub" in
            let* p =
              oidc_login env api idp ~subject:"owner-sub" ~claims:in_team
            in
            Alcotest.(check int) "owner" 200 p.status;
            let* u' = Store.get_user env.store u.id in
            Alcotest.(check string)
              "still no-access" "no-access"
              (Role.string_of_instance (Result.get_ok u').instance_role);
            let+ owners_after =
              Lwt.map
                (List.filter (fun (u : Store.user) ->
                     u.instance_role = Role.Owner))
                (users_of env)
            in
            Alcotest.(check int)
              "owners"
              (List.length owners_before)
              (List.length owners_after)));
    test "logins of one identity at once, on two servers, make one user"
      (fun env ->
        Test_db.with_second_store env.store (fun other ->
            let* before = user_count env in
            let create store i =
              Store.create_oidc_user store ~id:(Store.new_id ())
                ~email:"grace@example.com" ~password_hash:"x"
                ~issuer:"https://idp.example" ~subject:"grace"
                ~identity_email:None ~now:(Ptime_clock.now ())
              |> Lwt.map (fun r -> (i, r))
            in
            let* results =
              Lwt.all
                (List.init 10 (fun i ->
                     create (if i mod 2 = 0 then env.store else other) i))
            in
            let created =
              List.filter
                (function _, Ok (`Created _) -> true | _ -> false)
                results
            in
            Alcotest.(check int) "created once" 1 (List.length created);
            let ids =
              List.filter_map
                (function
                  | _, Ok (`Created (u : Store.user) | `Existing u) -> Some u.id
                  | _, Error e -> Alcotest.fail (Store.error_message e))
                results
            in
            Alcotest.(check int)
              "the same user" 1
              (List.length (List.sort_uniq compare ids));
            let+ after = user_count env in
            Alcotest.(check int) "one user" (before + 1) after));
  ]

(* Proposals with an OAuth slot: connecting at the provider before approving *)

let drive_service =
  `Assoc
    [
      ("name", `String "drive");
      ("host", `String "www.googleapis.com");
      ( "auth",
        `Assoc [ ("type", `String "bearer"); ("token", `String "DRIVE_TOKEN") ]
      );
    ]

(* A proposal of the drive service, its OAuth slot, and a static slot with
   its service. *)
let propose_oauth ?(oauth = fun env -> oauth_slot env) env token =
  let+ r =
    propose env token
      (`Assoc
         [
           ("services", `List [ drive_service; a_service "api.example.com" ]);
           ("credentials", `List [ oauth env; slot "EXAMPLE_KEY" ]);
         ])
  in
  proposal_id r

let the_form =
  [
    ("confirm-slot-DRIVE_TOKEN", "on");
    ("secret-DRIVE_TOKEN", marker ^ " secret");
    ("value-EXAMPLE_KEY", marker ^ " value");
  ]

(* The proposal's status, and whether the vault has each key. *)
let state_of env id =
  let* r = call_json env `GET ("/api/v1/vaults/main/proposals/" ^ id) () in
  let status = to_string (member "status" (expect "proposal" 200 r)) in
  let* r = call_json env `GET "/api/v1/vaults/main/credentials" () in
  let keys =
    List.map
      (fun j -> to_string (member "key" j))
      (items (expect "credentials" 200 r))
  in
  let+ r = call_json env `GET "/api/v1/vaults/main/services" () in
  let services =
    List.map
      (fun j -> to_string (member "name" j))
      (items (expect "services" 200 r))
  in
  (status, List.mem "DRIVE_TOKEN" keys, List.mem "EXAMPLE_KEY" keys, services)

let nothing_saved what env id =
  let+ st = state_of env id in
  Alcotest.(check (pair string (pair bool (pair bool (list string)))))
    (what ^ ": nothing saved")
    ("pending", (false, (false, [])))
    (let a, b, c, d = st in
     (a, (b, (c, d))))

(* The page at [path], in en and ja, does not say that the slot replaces a
   static credential. *)
let says_no_replacing env ~session what path =
  Lwt_list.iter_s
    (fun (lang, notice) ->
      let+ p = ui env ~session ~lang `GET path () in
      Alcotest.(check int) (what ^ ", " ^ lang) 200 p.status;
      check_contains (what ^ ", the slot, " ^ lang) p.text "DRIVE_TOKEN";
      Alcotest.(check bool)
        (what ^ ", says it replaces, " ^ lang)
        false (contains p.text notice))
    [
      ("en", "A static credential with this key exists");
      ("ja", "このキーの固定の credential があります");
    ]

let oauth_proposal_tests =
  [
    test "an agent proposes an OAuth slot, without a secret" (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* r =
          call_json env ~auth:(Token token) `GET
            ("/api/v1/session/proposals/" ^ id)
            ()
        in
        let j = expect "the agent reads it" 200 r in
        let slot =
          List.hd (Yojson.Safe.Util.to_list (member "credentials" j))
        in
        let o = member "oauth" slot in
        Alcotest.(check string)
          "token URL" env.endpoint.url
          (to_string (member "token_url" o));
        Alcotest.(check string)
          "authorize URL" "https://idp.example/authorize?access_type=offline"
          (to_string (member "authorize_url" o));
        Alcotest.(check string)
          "token auth" "post"
          (to_string (member "token_auth" o));
        let* r = call_json env `GET "/api/v1/audit?limit=100" () in
        let audit = Yojson.Safe.to_string (expect "audit" 200 r) in
        check_contains "the client is recorded" audit "\"token_url\"";
        let refused what ?(says = "") o =
          let+ r =
            propose env token
              (`Assoc
                 [
                   ( "credentials",
                     `List
                       [ `Assoc [ ("key", `String "X_TOKEN"); ("oauth", o) ] ]
                   );
                 ])
          in
          check_contains what
            (to_string (member "message" (expect what 422 r)))
            says
        in
        let client ?(token_url = env.endpoint.url)
            ?(authorize_url = "https://idp.example/authorize") extra =
          `Assoc
            ([
               ("authorize_url", `String authorize_url);
               ("token_url", `String token_url);
               ("client_id", `String "client-1");
             ]
            @ extra)
        in
        let* () =
          refused "a client secret" ~says:"oauth takes no client_secret"
            (client [ ("client_secret", `String "s") ])
        in
        let* () =
          refused "a refresh token" ~says:"oauth takes no refresh_token"
            (client [ ("refresh_token", `String "r") ])
        in
        let* () = refused "an unknown field" (client [ ("extra", `Null) ]) in
        let* () =
          refused "an HTTP token URL" ~says:"token_url is not an https URL"
            (client ~token_url:"http://idp.example/token" [])
        in
        let* () =
          refused "an HTTP authorize URL"
            ~says:"authorize_url is not an https URL"
            (client ~authorize_url:"http://idp.example/authorize" [])
        in
        let* () =
          refused "a host not in ASCII" ~says:"token_url"
            (client ~token_url:"https://g\xc3\xb6ogle.com/token" [])
        in
        (* What is kept, and shown, is what keystile will use. *)
        let* r =
          propose env token
            (`Assoc
               [
                 ( "credentials",
                   `List
                     [
                       `Assoc
                         [
                           ("key", `String "X_TOKEN");
                           ( "oauth",
                             client
                               ~authorize_url:"https://%67oogle.COM/authorize"
                               [] );
                         ];
                     ] );
               ])
        in
        let j = expect "a percent-encoded host" 201 r in
        Alcotest.(check string)
          "kept as used" "https://google.com/authorize"
          (to_string
             (member "authorize_url"
                (member "oauth"
                   (List.hd (Yojson.Safe.Util.to_list (member "credentials" j))))));
        let* () =
          refused "a scope with a space" ~says:"scopes must be strings"
            (client [ ("scopes", `List [ `String "a b" ]) ])
        in
        let* () =
          refused "a bad token auth" ~says:"token_auth"
            (client [ ("token_auth", `String "jwt") ])
        in
        let* () =
          refused "no client ID"
            (`Assoc [ ("authorize_url", `String "https://a.example/") ])
        in
        let* r =
          propose env token
            (`Assoc
               [
                 ( "credentials",
                   `List [ oauth_slot env; oauth_slot env ~key:"SHEETS_TOKEN" ]
                 );
               ])
        in
        check_contains "two OAuth slots"
          (to_string (member "message" (expect "two" 422 r)))
          "at most one OAuth slot";
        Lwt.return_unit);
    test "approving connects at the provider first, then saves it all at once"
      (fun env ->
        let* token = proposal_setup env in
        let* id =
          propose_oauth env token ~oauth:(fun env ->
              oauth_slot env
                ~authorize_url:
                  "https://accounts.idp.example/authorize?access_type=offline")
        in
        let* session, csrf = log_in env in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check_contains "the authorize host in ASCII, its domain in bold" p.text
          {|<span class="t2">accounts.</span><strong>idp.example</strong>|};
        check_contains "the token host" p.text {|<strong>localhost</strong>|};
        check_contains "a new token URL" p.text
          "No OAuth credential of this vault uses the token URL localhost";
        check_contains "its box" p.text {|name="confirm-slot-DRIVE_TOKEN"|};
        check_contains "the secret" p.text {|name="secret-DRIVE_TOKEN"|};
        check_contains "the redirect URL" p.text
          "https://keystile.example/oauth/callback";
        check_contains "the button" p.text "Connect and approve";
        (* Without the box. *)
        let* a =
          approve_oauth env ~session ~csrf id
            ~form:(List.remove_assoc "confirm-slot-DRIVE_TOKEN" the_form)
        in
        check_contains "the box is needed" a.to_provider.text "Check the box";
        let* () = nothing_saved "without the box" env id in
        (* Without the secret that token_auth post needs. *)
        let* a =
          approve_oauth env ~session ~csrf id
            ~form:(List.remove_assoc "secret-DRIVE_TOKEN" the_form)
        in
        check_contains "the secret is needed" a.to_provider.text
          "need client_secret";
        (* Up to the callback: nothing saved, and no cookie. *)
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
        in
        Alcotest.(check int) "to the provider" 303 a.to_provider.status;
        let u = Option.get a.location in
        Alcotest.(check (option string))
          "the provider" (Some "accounts.idp.example") (Uri.host u);
        Alcotest.(check (option string))
          "the scopes" (Some "drive openid")
          (Uri.get_query_param u "scope");
        if contains (Uri.to_string u) marker then
          Alcotest.fail "a secret goes to the browser";
        List.iter
          (fun c ->
            if not (String.starts_with ~prefix:(Ui.cookie_name ^ "=") c) then
              Alcotest.failf "a cookie on the way to the provider: %s" c)
          a.to_provider.set_cookies;
        let back = Option.get a.callback in
        Alcotest.(check int) "the page after the provider" 200 back.status;
        check_contains "its button" back.text
          {|action="/vaults/main/proposals/|};
        Alcotest.(check (list string))
          "no cookie after the provider" [] back.set_cookies;
        if contains back.text marker then Alcotest.fail "a secret in the page";
        let* () = nothing_saved "before the button" env id in
        (* The whole way. *)
        let* a = approve_oauth env ~session ~csrf id ~form:the_form in
        let f = Option.get a.finish in
        Alcotest.(check int) "approved" 303 f.status;
        check_contains "to the proposal" (Option.get f.location) "done=approved";
        let* st = state_of env id in
        let status, drive, example, services = st in
        Alcotest.(check (pair string (pair bool (pair bool (list string)))))
          "everything saved"
          ("approved", (true, (true, [ "drive"; "example" ])))
          (status, (drive, (example, List.sort compare services)));
        let form = List.hd env.endpoint.requests |> snd in
        Alcotest.(check (option string))
          "the secret went to the endpoint"
          (Some (marker ^ " secret"))
          (List.assoc_opt "client_secret" form);
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let* r =
          Store.get_oauth_refresh env.store ~vault_id:v.id ~key:"DRIVE_TOKEN"
        in
        let r = Option.get (Result.get_ok r) in
        Alcotest.(check string)
          "the token URL" env.endpoint.url r.client.token_url;
        Alcotest.(check (option string))
          "the scopes" (Some "drive openid") r.client.scopes;
        let* r = call_json env `GET "/api/v1/audit?limit=100" () in
        let audit = Yojson.Safe.to_string (expect "audit" 200 r) in
        Alcotest.(check bool) "no secret recorded" false (contains audit marker);
        let* events =
          Lwt.map Result.get_ok
            (Store.list_audit env.store
               { Store.audit_filter with audit_limit = 50 })
        in
        let with_id =
          List.filter_map
            (fun (e : Store.audit_event) ->
              if e.proposal_id = Some id then Some e.event_action else None)
            events
        in
        Alcotest.(check (list string))
          "recorded with the proposal, as the user"
          [
            "credential.set";
            "credential.set";
            "proposal.approve";
            "service.create";
            "service.create";
          ]
          (List.sort compare with_id);
        let approve_event =
          List.find
            (fun (e : Store.audit_event) -> e.event_action = "proposal.approve")
            events
        in
        Alcotest.(check string)
          "by the user" "owner@example.com" approve_event.actor.actor_label;
        Lwt.return_unit);
    test "URLs that the vault already uses need no box" (fun env ->
        let* token = proposal_setup env in
        (* A pasted OAuth credential: its token URL is known, but no
           authorization URL. *)
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/OTHER_TOKEN"
            ~body:
              (`Assoc
                 [
                   ( "oauth",
                     `Assoc
                       [
                         ("token_url", `String env.endpoint.url);
                         ("client_id", `String "client-1");
                         ("refresh_token", `String "refresh-0");
                       ] );
                 ])
            ()
        in
        let _ = expect "oauth credential" 204 r in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        Alcotest.(check bool)
          "the token URL is known" false
          (contains p.text "uses the token URL");
        check_contains "the authorization URL is not" p.text
          "was connected through the authorization URL at idp.example";
        check_contains "so a box" p.text {|name="confirm-slot-DRIVE_TOKEN"|};
        let* a =
          approve_oauth env ~session ~csrf id
            ~form:(List.remove_assoc "confirm-slot-DRIVE_TOKEN" the_form)
        in
        check_contains "checked on the server" a.to_provider.text
          "Check the box";
        let* a = approve_oauth env ~session ~csrf id ~form:the_form in
        Alcotest.(check int) "approved" 303 (Option.get a.finish).status;
        (* Both URLs are now the vault's. *)
        let propose_one slot =
          let+ r =
            propose env token (`Assoc [ ("credentials", `List [ slot ]) ])
          in
          proposal_id r
        in
        let* id = propose_one (oauth_slot env ~key:"SHEETS_TOKEN") in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        Alcotest.(check bool) "no box" false (contains p.text "confirm-slot-");
        let* a =
          approve_oauth env ~session ~csrf id
            ~form:[ ("secret-SHEETS_TOKEN", "s") ]
        in
        Alcotest.(check int) "approved" 303 (Option.get a.finish).status;
        (* Another authorization URL, with the same token URL. *)
        let* id =
          propose_one
            (oauth_slot env ~key:"MAIL_TOKEN"
               ~authorize_url:"https://login.other.example/authorize")
        in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check_contains "a new authorization URL" p.text
          "authorization URL at login.other.example";
        Alcotest.(check bool)
          "the token URL is known" false
          (contains p.text "uses the token URL");
        let* a =
          approve_oauth env ~session ~csrf id
            ~form:[ ("secret-MAIL_TOKEN", "s") ]
        in
        check_contains "a box is needed" a.to_provider.text "Check the box";
        let+ a =
          approve_oauth env ~session ~csrf id
            ~form:
              [ ("secret-MAIL_TOKEN", "s"); ("confirm-slot-MAIL_TOKEN", "on") ]
        in
        Alcotest.(check int) "approved" 303 (Option.get a.finish).status);
    test "an OAuth slot over a static credential says that it replaces it"
      (fun env ->
        let* token = proposal_setup env in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/DRIVE_TOKEN"
            ~body:(`Assoc [ ("value", `String "a static token") ])
            ()
        in
        let _ = expect "static" 204 r in
        let* session, csrf = log_in env in
        let* rejected = propose_oauth env token in
        let* p =
          ui env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ rejected ^ "/reject")
            ~form:[] ()
        in
        Alcotest.(check int) "rejected" 303 p.status;
        let* () =
          says_no_replacing env ~session "rejected"
            ("/vaults/main/proposals/" ^ rejected)
        in
        let* id = propose_oauth env token in
        let* p = ui env ~session `GET ("/vaults/main/proposals/" ^ id) () in
        check_contains "replaced" p.text
          "A static credential with this key exists";
        let* p =
          ui env ~session ~lang:"ja" `GET ("/vaults/main/proposals/" ^ id) ()
        in
        check_contains "in Japanese" p.text "このキーの固定の credential があります";
        (* The drive service now sends an existing key to a new host. *)
        let* a =
          approve_oauth env ~session ~csrf id
            ~form:(("confirm-0", "on") :: the_form)
        in
        Alcotest.(check int) "approved" 303 (Option.get a.finish).status;
        let* () =
          says_no_replacing env ~session "approved"
            ("/vaults/main/proposals/" ^ id)
        in
        let+ r = call_json env `GET "/api/v1/vaults/main/credentials" () in
        let drive =
          List.find
            (fun j -> to_string (member "key" j) = "DRIVE_TOKEN")
            (items (expect "credentials" 200 r))
        in
        Alcotest.(check string)
          "now OAuth" "oauth"
          (to_string (member "type" drive)));
    test "an approved OAuth slot does not say that it replaced a credential"
      (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let path = "/vaults/main/proposals/" ^ id in
        let* () = says_no_replacing env ~session "before" path in
        let* a = approve_oauth env ~session ~csrf id ~form:the_form in
        let after = Option.get (Option.get a.finish).location in
        Alcotest.(check string) "approved" (path ^ "?done=approved") after;
        let* () = says_no_replacing env ~session "just approved" after in
        says_no_replacing env ~session "opened again" path);
    test "no refresh token, or a callback too late, says what to do" (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        env.endpoint.answer <-
          Raw (200, {|{"access_token":"a","token_type":"bearer"}|});
        let* a, log =
          logged (fun () -> approve_oauth env ~session ~csrf id ~form:the_form)
        in
        check_contains "no refresh token" (Option.get a.finish).text
          "Reject the proposal";
        check_contains "logged" log
          (Printf.sprintf "approving proposal %s failed: no refresh token" id);
        List.iter
          (fun s ->
            Alcotest.(check bool) ("not logged: " ^ s) false (contains log s))
          [ marker; "code-1"; "access_token" ];
        let* () = nothing_saved "no refresh token" env id in
        env.endpoint.answer <- Tokens;
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
        in
        let u = Option.get a.location in
        let state = Option.get (Uri.get_query_param u "state") in
        let* p =
          ui env `GET
            ("/oauth/callback?"
            ^ Uri.encoded_of_query
                [ ("code", [ "code-1" ]); ("state", [ state ]) ])
            ()
        in
        Alcotest.(check int) "again" 403 p.status;
        check_contains "where to start again" p.text
          "open it again from the vault's Proposals tab";
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
        in
        let state =
          Option.get (Uri.get_query_param (Option.get a.location) "state")
        in
        let* p =
          ui
            ~api_of:(later_by (Api.connect_lifetime + 1))
            env `GET
            ("/oauth/callback?"
            ^ Uri.encoded_of_query
                [ ("code", [ "code-1" ]); ("state", [ state ]) ])
            ()
        in
        Alcotest.(check int) "too late" 403 p.status;
        check_contains "too late, where to start again" p.text
          "open it again from the vault's Proposals tab";
        nothing_saved "too late" env id);
    test "approving asks who you are once, before the provider" (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let* view =
          Lwt.map Result.get_ok
            (Store.view_proposal env.store ~vault_id:v.id id
               ~now:(Ptime_clock.now ()))
        in
        let* p =
          ui env ~confirm:false ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/approve")
            ~form:(("version", view.version) :: the_form)
            ()
        in
        Alcotest.(check int) "the page that asks" 200 p.status;
        check_contains "the page that asks" p.text {|action="/reauth"|};
        Alcotest.(check bool) "no secret shown" false (contains p.text marker);
        Alcotest.(check (option string))
          "not to the provider yet" None p.location;
        let* () = nothing_saved "waiting" env id in
        (* A stolen cookie alone cannot go on: the key is in the page, and
           the password is asked. *)
        let* p =
          ui env ~confirm:false ~session ~csrf `POST "/reauth"
            ~form:
              [
                ("reauth", Option.get (reauth_key p.text));
                ("password", "wrong password!");
              ]
            ()
        in
        Alcotest.(check int) "a wrong password" 401 p.status;
        let* p =
          ui env ~confirm:false ~session ~csrf `POST "/reauth"
            ~form:
              [
                ("reauth", Option.get (reauth_key p.text));
                ("password", owner_password);
              ]
            ()
        in
        Alcotest.(check int) "then to the provider" 303 p.status;
        let u = Uri.of_string (Option.get p.location) in
        let q k = Option.get (Uri.get_query_param u k) in
        env.endpoint.code <- Some ("code-1", q "code_challenge");
        let* back =
          ui env `GET
            ("/oauth/callback?"
            ^ Uri.encoded_of_query
                [ ("code", [ "code-1" ]); ("state", [ q "state" ]) ])
            ()
        in
        let key =
          let prefix = {|name="approval" value="|} in
          let i = find_from back.text 0 prefix + String.length prefix in
          String.sub back.text i (String.index_from back.text i '"' - i)
        in
        (* The button is not asked about again. *)
        let* f =
          ui env ~confirm:false ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/connected")
            ~form:[ ("approval", key) ]
            ()
        in
        Alcotest.(check int) "approved, without asking again" 303 f.status;
        let+ status, _, _, _ = state_of env id in
        Alcotest.(check string) "approved" "approved" status);
    test "the page after the provider is finished only by its session, once"
      (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let* other, other_csrf = log_in env in
        let key_of (a : oauth_approval) =
          let text = (Option.get a.callback).text in
          let prefix = {|name="approval" value="|} in
          let i = find_from text 0 prefix + String.length prefix in
          String.sub text i (String.index_from text i '"' - i)
        in
        let finish ?(extra = []) (session, csrf) key =
          ui env ~extra ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/connected")
            ~form:[ ("approval", key) ]
            ()
        in
        (* Another UI session of the same user. *)
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
        in
        let* p = finish (other, other_csrf) (key_of a) in
        check_contains "another session" p.text "started in another session";
        let* p = finish (session, csrf) (key_of a) in
        check_contains "taken" p.text "expired, was used";
        let* () = nothing_saved "another session" env id in
        (* Another site. *)
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
        in
        let* p =
          finish
            ~extra:[ ("Sec-Fetch-Site", "same-site") ]
            (session, csrf) (key_of a)
        in
        Alcotest.(check int) "another site" 403 p.status;
        let* () = nothing_saved "another site" env id in
        (* Too late. *)
        let key = key_of a in
        let* p =
          ui
            ~api_of:(later_by (Api.approval_finish_lifetime + 1))
            env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/connected")
            ~form:[ ("approval", key) ]
            ()
        in
        check_contains "too late" p.text "expired, was used";
        let* () = nothing_saved "too late" env id in
        (* The callback again, with its state: no approval waits for it. *)
        let* a = approve_oauth env ~session ~csrf id ~form:the_form in
        Alcotest.(check int) "approved" 303 (Option.get a.finish).status;
        let u = Option.get a.location in
        let* p =
          ui env `GET
            ("/oauth/callback?"
            ^ Uri.encoded_of_query
                [
                  ("code", [ "code-1" ]);
                  ("state", [ Option.get (Uri.get_query_param u "state") ]);
                ])
            ()
        in
        Alcotest.(check int) "the callback again" 403 p.status;
        let+ p = finish (session, csrf) (key_of a) in
        check_contains "the button again" p.text "expired, was used");
    test "stopping at the provider, or a failed exchange, approves nothing"
      (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form
            ~provider_code:false
        in
        let back = Option.get a.callback in
        Alcotest.(check int) "refused at the provider" 400 back.status;
        check_contains "said" back.text "nothing was saved";
        check_contains "the way back" back.text ("/vaults/main/proposals/" ^ id);
        let* () = nothing_saved "stopped" env id in
        env.endpoint.answer <- Error (400, "invalid_grant");
        let* a = approve_oauth env ~session ~csrf id ~form:the_form in
        let f = Option.get a.finish in
        check_contains "the exchange failed" f.text "nothing was saved";
        let* () = nothing_saved "exchange" env id in
        env.endpoint.answer <- Tokens;
        let* a = approve_oauth env ~session ~csrf id ~form:the_form in
        Alcotest.(check int) "then approved" 303 (Option.get a.finish).status;
        Lwt.return_unit);
    test "a change while at the provider approves nothing" (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let* a =
          approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
        in
        let requests = List.length env.endpoint.requests in
        let* r =
          call_json env `PUT "/api/v1/vaults/main/credentials/GITHUB_TOKEN"
            ~body:(`Assoc [ ("value", `String "changed") ])
            ()
        in
        let _ = expect "changed" 204 r in
        let text = (Option.get a.callback).text in
        let prefix = {|name="approval" value="|} in
        let i = find_from text 0 prefix + String.length prefix in
        let key = String.sub text i (String.index_from text i '"' - i) in
        let* p =
          ui env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/connected")
            ~form:[ ("approval", key) ]
            ()
        in
        check_contains "changed" p.text "changed while you were at the provider";
        Alcotest.(check int)
          "the code is not exchanged" requests
          (List.length env.endpoint.requests);
        nothing_saved "changed" env id);
    test "without --public-url an OAuth slot cannot be approved" (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let* session, csrf = log_in env in
        let api_of (a : Api.t) = { a with connect_callback = None } in
        let* p =
          ui ~api_of env ~session `GET ("/vaults/main/proposals/" ^ id) ()
        in
        check_contains "said" p.text "--public-url";
        Alcotest.(check bool)
          "no button" false
          (contains p.text "Connect and approve");
        let* v = Lwt.map Result.get_ok (Store.get_vault env.store "main") in
        let* view =
          Lwt.map Result.get_ok
            (Store.view_proposal env.store ~vault_id:v.id id
               ~now:(Ptime_clock.now ()))
        in
        let* p =
          ui ~api_of env ~session ~csrf `POST
            ("/vaults/main/proposals/" ^ id ^ "/approve")
            ~form:(("version", view.version) :: the_form)
            ()
        in
        check_contains "refused" p.text "connecting needs --public-url";
        nothing_saved "no public URL" env id);
  ]

(* The master password, changed by an owner in the API and in the UI: what
   came of it, and the reasons recorded meanwhile. *)

type change = Changed | Wrong | Limited | Too_short | Unreadable_key

let change_t =
  Alcotest.testable
    (Fmt.of_to_string (function
      | Changed -> "changed"
      | Wrong -> "wrong"
      | Limited -> "limited"
      | Too_short -> "too short"
      | Unreadable_key -> "unreadable key"))
    ( = )

let another_master = "another master 1"

type attempt = ?client:string -> ?next:string -> string -> change Lwt.t

let change_in_api ?client ?(next = another_master) env token current =
  let+ status, j =
    call_json env ~auth:(Token token) ?client `PUT "/api/v1/master-password"
      ~body:(`Assoc [ ("current", `String current); ("new", `String next) ])
      ()
  in
  match (status, j) with
  | 204, _ -> Changed
  | 403, _ -> Wrong
  | 422, j when contains (to_string (member "message" j)) "at least 12" ->
      Too_short
  | 422, j when contains (to_string (member "message" j)) "unreadable" ->
      Unreadable_key
  | 429, j when member "error" j = `String "too_many_attempts" -> Limited
  | _ -> Alcotest.failf "answered %d %s" status (Yojson.Safe.to_string j)

let change_in_ui ?client ?(next = another_master) env (session, csrf) current =
  let+ p =
    ui env ?client ~session ~csrf `POST "/settings/master-password"
      ~form:[ ("current", current); ("new", next) ]
      ()
  in
  match
    List.find_opt
      (fun (text, _) -> contains p.text text)
      [
        ("The master password was changed.", Changed);
        (">wrong master password<", Wrong);
        ("Too many failed attempts", Limited);
        ("must have at least 12 characters.", Too_short);
        ("invalid parameters", Unreadable_key);
      ]
  with
  | Some (_, c) -> c
  | None -> Alcotest.failf "answered %d %s" p.status p.text

(* In the API, and in the UI, for the owner of [env]. *)
let both_changes env : (attempt * attempt) Lwt.t =
  let+ session = log_in env in
  let api ?client ?next c = change_in_api ?client ?next env env.token c in
  let ui ?client ?next c = change_in_ui ?client ?next env session c in
  (api, ui)

(* The answer, and the one record of an attempt. Without an attempt there is
   none. *)
let changes env what expected f =
  let* c, events = events_of env f in
  Alcotest.check change_t what expected c;
  let* () =
    match expected with
    | Wrong ->
        check_record what env ("user.reauth_fail", "wrong_master_password")
    | Limited -> check_record what env ("user.reauth_fail", "too_many_attempts")
    | Changed -> check_record what env ("master_password.set", "")
    | Too_short | Unreadable_key -> Lwt.return_unit
  in
  Alcotest.(check int)
    (what ^ ": records")
    (match expected with Too_short | Unreadable_key -> 0 | _ -> 1)
    (List.length events);
  Lwt.return_unit

let times n f = Lwt_list.iter_s (fun _ -> f ()) (List.init n Fun.id)
let wrong_master = "wrong password!"

(* An email of a login that names the owner's master password. *)
let like_master = "master password:owner@example.com"

let master_password_tests =
  let each name (f : env -> attempt -> unit Lwt.t) =
    [
      test (name ^ ", in the API") (fun env ->
          let* api, _ = both_changes env in
          f env api);
      test (name ^ ", in the UI") (fun env ->
          let* _, ui = both_changes env in
          f env ui);
    ]
  in
  each "five wrong ones, then none is tried" (fun env change ->
      (* A new one that is too short is not an attempt. *)
      let* () =
        times 6 (fun () ->
            changes env "too short" Too_short (fun () ->
                change ~next:"short" wrong_master))
      in
      let* () =
        times 5 (fun () ->
            changes env "wrong" Wrong (fun () -> change wrong_master))
      in
      let* () =
        changes env "too short still" Too_short (fun () ->
            change ~next:"short" master)
      in
      let* () = changes env "limited" Limited (fun () -> change master) in
      let* r = Master_key.unlock env.store ~master_password:master in
      Alcotest.(check bool) "unchanged" true (Result.is_ok r);
      (* Nor is the key read, without which nothing can be computed. *)
      let* k = Store.get_master_key env.store in
      let k = Option.get (Result.get_ok k) in
      let* r =
        Store.set_master_key env.store { k with kdf_params = "unreadable" }
      in
      Result.get_ok r;
      let* () = changes env "not read" Limited (fun () -> change master) in
      changes env "read for another address" Unreadable_key (fun () ->
          change ~client:"192.0.2.9:1234" master))
  @ each "the right one starts the count again" (fun env change ->
      let wrong n =
        times n (fun () ->
            changes env "wrong" Wrong (fun () -> change wrong_master))
      in
      let* () = wrong 4 in
      let* () = changes env "changed" Changed (fun () -> change master) in
      let* () = wrong 5 in
      changes env "limited" Limited (fun () -> change another_master))
  @ [
      test "the API and the UI count together, apart from the login" (fun env ->
          let* api, ui = both_changes env in
          let wrong what f =
            changes env what Wrong (fun () -> f wrong_master)
          in
          let* () = times 3 (fun () -> wrong "UI" ui) in
          let* () = times 2 (fun () -> wrong "API" api) in
          let* () = changes env "UI limited" Limited (fun () -> ui master) in
          let* () = changes env "API limited" Limited (fun () -> api master) in
          let log_in ?client password =
            call_json env ?client
              ~auth:(Basic ("owner@example.com", password))
              `POST "/api/v1/tokens"
              ~body:(`Assoc [ ("name", `String "cli") ])
              ()
          in
          let* r = log_in owner_password in
          let _ = expect "the login is not limited" 201 r in
          (* From another address, where the login is limited first. *)
          let client = "192.0.2.9:1234" in
          let* () =
            times 5 (fun () ->
                let+ r = log_in ~client wrong_master in
                ignore (expect "wrong login" 401 r))
          in
          let* r = log_in ~client owner_password in
          let _ = expect "the login is limited" 429 r in
          changes env "the master password is not" Changed (fun () ->
              api ~client master));
      test "a login that succeeds does not start the count again" (fun env ->
          let* api, _ = both_changes env in
          let* _, _, password = add_user env ~email:like_master No_access in
          let wrong () =
            changes env "wrong" Wrong (fun () -> api wrong_master)
          in
          let* () = times 4 wrong in
          let* _ = ui_session env ~email:like_master ~password in
          let* () = wrong () in
          changes env "limited" Limited (fun () -> api master));
      test "logins that fail are not in the count" (fun env ->
          let* api, _ = both_changes env in
          let* () =
            times 5 (fun () ->
                let+ p =
                  ui env `POST "/login"
                    ~form:[ ("email", like_master); ("password", wrong_master) ]
                    ()
                in
                Alcotest.(check int) "wrong login" 401 p.status)
          in
          changes env "changed" Changed (fun () -> api master));
      test "one address has one limit for logins and the master password"
        (fun env ->
          let* api, change_ui = both_changes env in
          let client = "192.0.2.9:1234" in
          let* () =
            Lwt_list.iter_s
              (fun i ->
                let email = Printf.sprintf "user-%d@example.com" i in
                let+ p =
                  ui env ~client `POST "/login"
                    ~form:[ ("email", email); ("password", wrong_master) ]
                    ()
                in
                Alcotest.(check int) "wrong login" 401 p.status)
              (List.init 100 Fun.id)
          in
          let* () =
            changes env "API limited" Limited (fun () -> api ~client master)
          in
          let* () =
            changes env "UI limited" Limited (fun () ->
                change_ui ~client master)
          in
          changes env "another address" Changed (fun () -> api master));
      test "one that reaches the limit in one place is refused in the other"
        (fun env ->
          let* api, ui = both_changes env in
          let reach f client =
            times 5 (fun () ->
                changes env "wrong" Wrong (fun () -> f client wrong_master))
          in
          let api client c = api ~client c and ui client c = ui ~client c in
          let a = "192.0.2.1:1" and b = "192.0.2.2:1" in
          let* () = reach api a in
          let* () =
            changes env "API, then UI" Limited (fun () -> ui a master)
          in
          let* () = reach ui b in
          changes env "UI, then API" Limited (fun () -> api b master));
      test "the limit ends after 15 minutes" (fun env ->
          let clock = ref (Ptime_clock.now ()) in
          let env =
            { env with api = { env.api with now = (fun () -> !clock) } }
          in
          let* api, ui = both_changes env in
          let after seconds =
            clock :=
              Option.get (Ptime.add_span !clock (Ptime.Span.of_int_s seconds))
          in
          let* () =
            times 5 (fun () ->
                changes env "wrong" Wrong (fun () -> api wrong_master))
          in
          after (15 * 60);
          let* () = changes env "API, before" Limited (fun () -> api master) in
          let* () = changes env "UI, before" Limited (fun () -> ui master) in
          after 1;
          let* () = changes env "UI, after" Wrong (fun () -> ui wrong_master) in
          changes env "API, after" Changed (fun () -> api master));
      test "one owner's failures do not limit another" (fun env ->
          let* api, ui = both_changes env in
          let* _, token, password =
            add_user env ~email:"bob@example.com" Owner
          in
          let* session = ui_session env ~email:"bob@example.com" ~password in
          let* () =
            times 5 (fun () ->
                changes env "wrong" Wrong (fun () -> api wrong_master))
          in
          let* () = changes env "limited" Limited (fun () -> ui master) in
          let* () =
            changes env "another owner, in the API" Changed (fun () ->
                change_in_api env token master)
          in
          let* () =
            changes env "another owner, in the UI" Changed (fun () ->
                change_in_ui env ~next:master session another_master)
          in
          changes env "limited still" Limited (fun () -> api master));
    ]

(* Passwords are hashed and checked in a thread, one at a time (ADR 051). *)

module Scrypt_slot = Keystile_web.Scrypt_slot

(* Takes the slot, once it is free, until the function it returns is called;
   calling it again does nothing. *)
let take_slot () =
  let r, w = Unix.pipe ~cloexec:true () in
  let held =
    Scrypt_slot.run (fun () ->
        ignore (Unix.read r (Bytes.create 1) 0 1);
        Unix.close r)
  in
  let close = lazy (Unix.close w) in
  fun () ->
    Lazy.force close;
    held

(* [request] computes [n] times, each in the slot: it waits while a test has
   the slot, and the API answers others meanwhile. *)
let waits_for_slot env what n request =
  let free = ref (take_slot ()) in
  let rec go i answer =
    let* () =
      Lwt_list.iter_s
        (fun _ ->
          let* () = Lwt_unix.sleep 0.005 in
          let+ r = call_json env ~auth:Anonymous `GET "/healthz" () in
          ignore (expect (what ^ ": healthz meanwhile") 200 r))
        (List.init 10 Fun.id)
    in
    if not (Lwt.is_sleeping answer) then
      Alcotest.failf "%s: computation %d did not wait for the slot" what i;
    let this = !free in
    if i = n then
      let* () = this () in
      answer
    else (
      free := take_slot ();
      let* () = this () in
      go (i + 1) answer)
  in
  (* Whichever holds the slot when a check fails, the next tests get it. *)
  Lwt.finalize (fun () -> go 1 (request ())) (fun () -> !free ())

let slot_tests =
  [
    test "one at a time" (fun _ ->
        let running = Atomic.make 0 and most = Atomic.make 0 in
        let+ l =
          Lwt_list.map_p
            (fun i ->
              Scrypt_slot.run (fun () ->
                  let now = 1 + Atomic.fetch_and_add running 1 in
                  if now > Atomic.get most then Atomic.set most now;
                  Thread.delay 0.002;
                  Atomic.decr running;
                  i))
            (List.init 20 Fun.id)
        in
        Alcotest.(check (list int)) "all of them ran" (List.init 20 Fun.id) l;
        Alcotest.(check int) "at once" 1 (Atomic.get most));
    test "the slot is free again after an exception" (fun _ ->
        Lwt_list.iter_s
          (fun e ->
            let* r =
              Lwt_result.catch (fun () ->
                  Lwt_unix.with_timeout 10. (fun () ->
                      Scrypt_slot.run (fun () -> raise e)))
            in
            (match r with
            | Error e' when e' = e -> ()
            | _ -> Alcotest.failf "not %s" (Printexc.to_string e));
            let+ x = Scrypt_slot.run (fun () -> 1) in
            Alcotest.(check int) "the next one" 1 x)
          [ Crypto.Scrypt_failed; Exit; Stack_overflow ]);
    test "a request that is given up leaves the slot to the next" (fun _ ->
        let free = take_slot () in
        let waiting = Scrypt_slot.run (fun () -> Alcotest.fail "it ran") in
        let next = Scrypt_slot.run (fun () -> 1) in
        Lwt.cancel waiting;
        let* () = free () in
        let+ x = next in
        Alcotest.(check int) "the next one" 1 x);
    test "a computation that fails is not a wrong password, and frees the slot"
      (fun env ->
        (* OpenSSL refuses these parameters. *)
        let api = { env.api with scrypt = { log_n = 16; r = 1; p = 1 } } in
        let create env =
          call_json env `POST "/api/v1/users"
            ~body:
              (`Assoc
                 [
                   ("email", `String "bob@example.com");
                   ("password", `String "password of bob");
                 ])
            ()
        in
        let* r = Lwt_result.catch (fun () -> create { env with api }) in
        (match r with
        | Error Crypto.Scrypt_failed -> ()
        | _ -> Alcotest.fail "the user was created");
        let+ r = create env in
        ignore (expect "the next one" 201 r));
    test "a check that fails is not a wrong password, for an unknown email too"
      (fun env ->
        (* OpenSSL refuses these parameters, also for the hash that stands in
           for the unknown user's. *)
        let api = { env.api with scrypt = { log_n = 16; r = 1; p = 1 } } in
        let+ r =
          waits_for_slot env "unknown email" 1 (fun () ->
              Lwt_result.catch (fun () ->
                  call_json { env with api }
                    ~auth:(Basic ("nobody@example.com", "wrong password!"))
                    `POST "/api/v1/tokens"
                    ~body:(`Assoc [ ("name", `String "cli") ])
                    ()))
        in
        match r with
        | Error Crypto.Scrypt_failed -> ()
        | Error e -> raise e
        | Ok (status, _) -> Alcotest.failf "answered %d" status);
    test "every password waits for the slot, and others are answered"
      (fun env ->
        let log_in_as email password () =
          call_json env
            ~auth:(Basic (email, password))
            `POST "/api/v1/tokens"
            ~body:(`Assoc [ ("name", `String "cli") ])
            ()
        in
        let* r =
          waits_for_slot env "API login" 1
            (log_in_as "owner@example.com" owner_password)
        in
        let _ = expect "API login" 201 r in
        let* r =
          waits_for_slot env "wrong password" 1
            (log_in_as "owner@example.com" "wrong password!")
        in
        let _ = expect "wrong password" 401 r in
        let* r =
          waits_for_slot env "unknown email" 1
            (log_in_as "nobody@example.com" "wrong password!")
        in
        let _ = expect "unknown email" 401 r in
        let* session, csrf =
          waits_for_slot env "UI login" 1 (fun () -> log_in env)
        in
        let* r =
          waits_for_slot env "API user" 1 (fun () ->
              call_json env `POST "/api/v1/users"
                ~body:
                  (`Assoc
                     [
                       ("email", `String "bob@example.com");
                       ("password", `String "password of bob");
                     ])
                ())
        in
        let _ = expect "API user" 201 r in
        (* The confirmation, then the new user. *)
        let* p =
          waits_for_slot env "UI user" 2 (fun () ->
              ui env ~session ~csrf `POST "/users"
                ~form:
                  [
                    ("email", "carol@example.com");
                    ("password", "password of carol");
                    ("instance_role", "member");
                  ]
                ())
        in
        Alcotest.(check int) "UI user" 303 p.status;
        (* The current password, then the new one. *)
        let* p =
          waits_for_slot env "UI password" 2 (fun () ->
              ui env ~session ~csrf `POST "/account/password"
                ~form:[ ("current", owner_password); ("new", "new password 1") ]
                ())
        in
        check_contains "UI password" p.text "password was changed";
        let+ r =
          waits_for_slot env "API password" 2 (fun () ->
              call_json env `PUT "/api/v1/me/password"
                ~body:
                  (`Assoc
                     [
                       ("current", `String "new password 1");
                       ("new", `String "new password 2");
                     ])
                ())
        in
        ignore (expect "API password" 204 r));
    test "a user made at the provider's login waits for the slot" (fun env ->
        with_idp ~create_users:team env (fun idp api ->
            let+ p =
              waits_for_slot env "OpenID Connect" 1 (fun () ->
                  oidc_login env api idp ~subject:"carol" ~claims:in_team)
            in
            Alcotest.(check int) "logged in" 200 p.status));
    test "the API answers while a password is hashed" (fun env ->
        let hashed =
          Api.hash_password
            { env.api with scrypt = Crypto.default_scrypt }
            "password of bob"
        in
        let rec count n =
          if Lwt.is_sleeping hashed then
            let* r = call_json env ~auth:Anonymous `GET "/healthz" () in
            let _ = expect "healthz" 200 r in
            count (n + 1)
          else Lwt.return n
        in
        let* n = count 0 in
        let+ _ = hashed in
        if n < 10 then Alcotest.failf "only %d answers" n);
  ]

(* Whom a change is made for is checked when the request arrives, and again
   when the change is saved (ADR 052). *)

(* A request, and whether [change] was made before its answer. *)
let changed_during ~headers meth target body change =
  let req =
    Dream.request ~method_:meth ~target
      ~headers:
        (("Content-Length", string_of_int (String.length body)) :: headers)
      ""
  in
  (* Made here, so that [change] is not made for the request. *)
  let start, reached = Lwt.wait () in
  let changed = Lwt.bind start change in
  let step = ref `Change in
  let read ~data ~flush:_ ~ping:_ ~pong:_ ~close ~exn =
    let send () =
      let n = String.length body in
      let b = Bigarray.(Array1.create char c_layout n) in
      String.iteri (fun i c -> b.{i} <- c) body;
      step := `End;
      data b 0 n true true
    in
    match !step with
    | `Change ->
        Lwt.wakeup reached ();
        Lwt.on_any changed send exn
    | `End -> close 1000
  in
  Dream_pure.(
    Message.set_server_stream req
      (Stream.stream
         (Stream.reader ~read ~close:ignore ~abort:ignore)
         Stream.no_writer));
  let asked () = !step = `End in
  (req, asked)

(* The answer to an API request while [change] happens. *)
let api_during env ?api ~token meth target body change =
  let req, asked =
    changed_during
      ~headers:[ ("Authorization", "Bearer " ^ token) ]
      meth target
      (Yojson.Safe.to_string body)
      change
  in
  let* resp = Web.handler (Option.value api ~default:env.api) req in
  let+ text = Dream.body resp in
  Alcotest.(check bool) (target ^ ": the change happened") true (asked ());
  ( Dream.status_to_int (Dream.status resp),
    if text = "" then `Null else Yojson.Safe.from_string text )

(* The same for a form of the UI. *)
let form_during env ~session ~csrf target form change =
  let req, asked =
    changed_during
      ~headers:
        [
          ("Cookie", Ui.cookie_name ^ "=" ^ session);
          ("X-CSRF-Token", csrf);
          ("Content-Type", "application/x-www-form-urlencoded");
        ]
      `POST target
      (Dream.to_form_urlencoded form)
      change
  in
  let* resp = Web.handler env.api req in
  let+ text = Dream.body resp in
  Alcotest.(check bool) (target ^ ": the change happened") true (asked ());
  (Dream.status_to_int (Dream.status resp), Dream.header resp "Location", text)

(* What [f] recorded as made by [who]: a refused change, nothing. *)
let made_by env who f =
  let+ x, events = events_of env f in
  ( x,
    List.filter_map
      (fun (e : Store.audit_event) ->
        if e.actor.actor_label = who then Some e.event_action else None)
      events )

let stored what = function
  | Ok x -> x
  | Error e -> Alcotest.failf "%s: %s" what (Store.error_message e)

let actions = Alcotest.(list string)
let done_ what p = Lwt.map (fun r -> stored what r |> ignore) p

(* The answer to [request], when [change] is made before it. *)
let while_waiting env what request change =
  let free = take_slot () in
  Lwt.finalize
    (fun () ->
      let answer = request () in
      let* () =
        Lwt_list.iter_s
          (fun _ ->
            let* () = Lwt_unix.sleep 0.005 in
            let+ r = call_json env ~auth:Anonymous `GET "/healthz" () in
            ignore (expect (what ^ ": healthz meanwhile") 200 r))
          (List.init 10 Fun.id)
      in
      if not (Lwt.is_sleeping answer) then
        Alcotest.failf "%s did not wait for the slot" what;
      let* () = change () in
      let* () = free () in
      answer)
    free

let set_password env (u : Store.user) password =
  done_ "password"
    (Store.change_password env.store ~user_id:u.id ~keep_hash:None
       (Crypto.hash_password ~params:fast password))

let api_token_id env (u : Store.user) =
  let+ l = Store.list_api_tokens env.store ~user_id:u.id in
  (List.hd (stored "tokens" l) : Store.api_token).id

(* Changing one's own password, in the API and in the UI. *)
let password_link_url_tests =
  let maker = "maker@example.com" in
  let deleted who auth email =
    Printf.sprintf "user.link_url_delete %s %s user %s" who auth email
  in
  let each name f =
    let in_api env ~token ~session:_ ?lang:_ ~current next =
      let+ r =
        call_json env ~auth:(Token token) `PUT "/api/v1/me/password"
          ~body:(`Assoc [ ("current", `String current); ("new", `String next) ])
          ()
      in
      (r, "")
    and in_ui env ~token:_ ~session:(session, csrf) ?lang ~current next =
      let+ p =
        ui env ~session ~csrf ?lang `POST "/account/password"
          ~form:[ ("current", current); ("new", next) ]
          ()
      in
      ((p.status, `Null), p.text)
    in
    [
      test (name ^ ", in the API") (fun env -> f env `Api in_api);
      test (name ^ ", in the UI") (fun env -> f env `Ui in_ui);
    ]
  in
  each "a new password ends one's unused link URLs" (fun env where change ->
      with_idp env (fun idp api ->
          let* u, token, password = add_user env ~email:maker Owner in
          let* bob, _, _ = add_user env ~email:"bob@example.com" Member in
          let* carol, _, _ = add_user env ~email:"carol@example.com" Member in
          let* session = ui_session env ~email:maker ~password in
          let change ?lang ~current next =
            change env ~token ~session ?lang ~current next
          in
          let auth =
            match where with `Api -> "api_token" | `Ui -> "ui_session"
          in
          let new_code created_by user =
            let+ url = Api.new_link_url api ~created_by user in
            let url, _ = Result.get_ok url in
            List.nth (String.split_on_char '#' url) 1
          in
          let open_url code =
            go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
          in
          let refused what (p : page) =
            Alcotest.(check int) what 410 p.status;
            Alcotest.(check (option string))
              (what ^ ": no session") None p.cookie
          in
          let saved what ((status, _), _) =
            Alcotest.(check int)
              what
              (match where with `Api -> 204 | `Ui -> 200)
              status
          in
          let in_page text sub =
            match where with
            | `Api -> ()
            | `Ui -> check_contains "page" text sub
          in
          (* None to delete: the message says nothing of them. *)
          let* (r, text), events =
            events_of env (fun () -> change ~current:password "new password 1")
          in
          saved "none" (r, text);
          in_page text
            "The password was changed; other sessions were logged out.</";
          check_events "none"
            [ Printf.sprintf "user.password %s %s user %s" maker auth maker ]
            events;
          let* used = new_code u.id carol in
          let* p = open_url used in
          let* p = callback env api idp ~subject:"carol-at-idp" p in
          Alcotest.(check int) "used" 200 p.status;
          let* opened = new_code u.id bob in
          let* unopened = new_code u.id carol in
          let* first = owner_id env in
          let* others = new_code first bob in
          (* Passwords that are not changed. *)
          let* (status, _), _ =
            change ~current:"wrong password!" "new password 2"
          in
          Alcotest.(check int)
            "wrong"
            (match where with `Api -> 403 | `Ui -> 200)
            status;
          let* (status, _), _ = change ~current:"new password 1" "short" in
          Alcotest.(check int)
            "too short"
            (match where with `Api -> 422 | `Ui -> 200)
            status;
          let* at_provider = open_url opened in
          Alcotest.(check int) "to the provider" 303 at_provider.status;
          let* p = open_url unopened in
          Alcotest.(check int) "still usable" 303 p.status;
          let* r, events =
            events_of env (fun () ->
                change ~current:"new password 1" "new password 2")
          in
          saved "two" r;
          in_page (snd r)
            "other sessions were logged out. The 2 unused link URLs you \
             created stopped working too. Create and send new ones if needed.";
          Alcotest.(check (list string))
            "two"
            [
              deleted maker auth "bob@example.com";
              deleted maker auth "carol@example.com";
              Printf.sprintf "user.password %s %s user %s" maker auth maker;
            ]
            (List.sort compare (List.map summary events));
          let* p = callback env api idp ~subject:"bob-at-idp" at_provider in
          refused "at the provider" p;
          let* p = open_url unopened in
          refused "not opened yet" p;
          let* p = open_url others in
          let* p = callback env api idp ~subject:"bob-at-idp" p in
          Alcotest.(check int) "another owner's" 200 p.status;
          (* What was linked with a used one stays. *)
          let* p = oidc_login env api idp ~subject:"carol-at-idp" in
          Alcotest.(check int) "carol logs in" 200 p.status;
          let* _ = new_code u.id bob in
          let* r = change ~current:"new password 2" "new password 3" in
          saved "one" r;
          in_page (snd r)
            "The unused link URL you created stopped working too. Create and \
             send a new one if needed.";
          let* _ = new_code u.id bob in
          let+ r =
            change ~lang:"ja" ~current:"new password 3" "new password 4"
          in
          saved "in Japanese" r;
          in_page (snd r)
            "ほかのセッションはログアウトしました。 あなたが作った未使用の結びつけ URL（1 \
             件）も使えなくなりました。必要なら作り直して送ってください。"))
  @ each "link URLs stay when the password was changed meanwhile"
      (fun env _ change ->
        with_idp env (fun _ api ->
            let* u, token, password = add_user env ~email:maker Owner in
            let* bob, _, _ = add_user env ~email:"bob@example.com" Member in
            let* session = ui_session env ~email:maker ~password in
            let code = "a code" in
            let* (_ : (int * _) * string), made =
              made_by env maker (fun () ->
                  while_waiting env "password"
                    (fun () ->
                      change env ~token ~session ~current:password
                        "new password 1")
                    (fun () ->
                      let* () =
                        done_ "password"
                          (Store.change_password env.store ~user_id:u.id
                             ~keep_hash:(Some (Crypto.hash_token (fst session)))
                             (Crypto.hash_password ~params:fast
                                "the other password"))
                      in
                      (* Made after that change. *)
                      done_ "link URL"
                        (Store.create_link_url env.store ~user_id:bob.id
                           ~token_hash:(Crypto.hash_token code) ~created_by:u.id
                           ~expires_at:
                             (Option.get
                                (Ptime.add_span (Ptime_clock.now ())
                                   (Ptime.Span.of_int_s 3600))))))
            in
            Alcotest.check actions "refused" [ "user.reauth_fail" ] made;
            let+ p =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            Alcotest.(check int) "still usable" 303 p.status))

(* Unlinking an account, by its user or by another owner, in the API and on
   each page of the UI that does it. *)
let unlink_link_url_tests =
  let maker = "maker@example.com" and other = "owner@example.com" in
  (* The answer to unlinking [id] of the user [u] as [who]. [session] is
     theirs. *)
  let api who path env ~token ~session:_ (u : Store.user) id =
    let auth =
      match who with `Self -> Token token | `Other -> Token env.token
    in
    let+ status, _ = call_json env ~auth `DELETE (path u.id id) () in
    status
  and page path env ~token:_ ~session:(session, csrf) (u : Store.user) id =
    let+ p =
      ui env ~session ~csrf `POST (path u.id id ^ "/delete") ~form:[] ()
    in
    p.status
  in
  let api_users = Printf.sprintf "/api/v1/users/%s/identities/%s"
  and users = Printf.sprintf "/users/%s/identities/%s" in
  List.map
    (fun (name, who, where, unlink) ->
      test ("unlinking ends the unused link URLs of the user: " ^ name)
        (fun env ->
          with_idp env (fun idp api ->
              let* u, token, password = add_user env ~email:maker Owner in
              let* bob, _, _ = add_user env ~email:"bob@example.com" Member in
              let* carol, _, _ =
                add_user env ~email:"carol@example.com" Member
              in
              let* i =
                Lwt.map (stored "link")
                  (Store.link_identity env.store ~user_id:u.id
                     ~issuer:(Fake_idp.issuer idp) ~subject:"maker-at-idp"
                     ~email:None)
              in
              let* session =
                match who with
                | `Self -> ui_session env ~email:maker ~password
                | `Other -> log_in env
              in
              let unlink = unlink env ~token ~session u in
              let new_code created_by user =
                let+ url = Api.new_link_url api ~created_by user in
                let url, _ = Result.get_ok url in
                List.nth (String.split_on_char '#' url) 1
              in
              let open_url code =
                go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
              in
              let refused what (p : page) =
                Alcotest.(check int) what 410 p.status;
                Alcotest.(check (option string))
                  (what ^ ": no session") None p.cookie
              in
              let* used = new_code u.id carol in
              let* p = open_url used in
              let* p = callback env api idp ~subject:"carol-at-idp" p in
              Alcotest.(check int) "used" 200 p.status;
              let* opened = new_code u.id bob in
              let* unopened = new_code u.id carol in
              let* first = owner_id env in
              let* for_maker = new_code first u in
              let* status, events =
                events_of env (fun () -> unlink "unknown")
              in
              Alcotest.(check int) "unknown" 404 status;
              check_events "unknown" [] events;
              let* at_provider = open_url opened in
              Alcotest.(check int) "to the provider" 303 at_provider.status;
              let* p = open_url unopened in
              Alcotest.(check int) "still usable" 303 p.status;
              let* status, events = events_of env (fun () -> unlink i.id) in
              Alcotest.(check int)
                "unlinked"
                (match where with `Api -> 204 | `Ui -> 303)
                status;
              let by =
                Printf.sprintf "%s %s"
                  (match who with `Self -> maker | `Other -> other)
                  (match where with `Api -> "api_token" | `Ui -> "ui_session")
              in
              Alcotest.(check (list string))
                "recorded"
                [
                  Printf.sprintf "identity.delete %s identity -" by;
                  Printf.sprintf "user.link_url_delete %s user bob@example.com"
                    by;
                  Printf.sprintf
                    "user.link_url_delete %s user carol@example.com" by;
                ]
                (List.sort compare (List.map summary events));
              let* p = callback env api idp ~subject:"bob-at-idp" at_provider in
              refused "at the provider" p;
              let* p = open_url unopened in
              refused "not opened yet" p;
              let* p = oidc_login env api idp ~subject:"maker-at-idp" in
              Alcotest.(check int) "no longer logs in" 403 p.status;
              (* A URL that another owner made for the user links a new
                 account. *)
              let* p = open_url for_maker in
              let* p = callback env api idp ~subject:"maker-again" p in
              Alcotest.(check int) "another owner's" 200 p.status;
              let* p = oidc_login env api idp ~subject:"carol-at-idp" in
              Alcotest.(check int) "carol logs in" 200 p.status;
              let+ status, _ =
                call_json env ~auth:(Token token) `GET "/api/v1/me/identities"
                  ()
              in
              Alcotest.(check int) "the API token" 200 status)))
    [
      ( "their own, in the API",
        `Self,
        `Api,
        api `Self (fun _ -> Printf.sprintf "/api/v1/me/identities/%s") );
      ( "their own, on the account page",
        `Self,
        `Ui,
        page (fun _ -> Printf.sprintf "/account/identities/%s") );
      ("their own, on their user page", `Self, `Ui, page users);
      ("another owner, in the API", `Other, `Api, api `Other api_users);
      ("another owner, on the user's page", `Other, `Ui, page users);
    ]
  @ [
      test "the confirmation of unlinking counts the link URLs" (fun env ->
          let* u, _, password = add_user env ~email:maker Owner in
          let* _ =
            Lwt.map (stored "link")
              (Store.link_identity env.store ~user_id:u.id
                 ~issuer:"https://idp.test" ~subject:"maker-at-idp" ~email:None)
          in
          let* first = owner_id env in
          let* session, _ = log_in env in
          let* own, _ = ui_session env ~email:maker ~password in
          let make created_by hash seconds =
            done_ "link URL"
              (Store.create_link_url env.store ~user_id:u.id ~token_hash:hash
                 ~created_by
                 ~expires_at:
                   (Option.get
                      (Ptime.add_span (Ptime_clock.now ())
                         (Ptime.Span.of_int_s seconds))))
          in
          (* The whole confirmation, on the page of each. *)
          let check what ?lang ~theirs mine =
            Lwt_list.iter_s
              (fun (path, session, text) ->
                let+ p = ui env ~session ?lang `GET path () in
                check_contains
                  (Printf.sprintf "%s, %s" what path)
                  p.text
                  (Printf.sprintf {|data-hx-confirm="%s"|} text))
              [
                ("/users/" ^ u.id, session, theirs);
                ("/users/" ^ u.id, own, mine);
                ("/account", own, mine);
              ]
          in
          let theirs =
            "Unlink maker-at-idp? The user&#x27;s sessions in the Web UI end."
          and mine =
            "Unlink maker-at-idp? Your other sessions in the Web UI end."
          in
          let* () = make u.id "expired" (-1) in
          let* () = make first "another's" 60 in
          let* () = check "none" ~theirs mine in
          let* () = make u.id "one" 60 in
          let* () =
            check "one"
              ~theirs:
                (theirs ^ " The unused link URL they created stops working too.")
              (mine ^ " The unused link URL you created stops working too.")
          in
          let* () = make u.id "two" 60 in
          let* () =
            check "two"
              ~theirs:
                (theirs
               ^ " The 2 unused link URLs they created stop working too.")
              (mine ^ " The 2 unused link URLs you created stop working too.")
          in
          check "Japanese" ~lang:"ja"
            ~theirs:
              "maker-at-idp の結びつけを外しますか？ このユーザーの Web UI のセッションは終わります。 \
               この人が作った未使用の結びつけ URL（2 件）も使えなくなります。"
            "maker-at-idp の結びつけを外しますか？ ほかの Web UI のセッションは終わります。 \
             あなたが作った未使用の結びつけ URL（2 件）も使えなくなります。");
    ]

(* A user's page, and revoking there the unused link URLs for the user. *)
let bob_email = "bob@example.com"

let new_link_url env ?(seconds = 3600) ~code created_by (u : Store.user) =
  Lwt.map (stored "link URL")
    (Store.create_link_url env.store ~user_id:u.id
       ~token_hash:(Crypto.hash_token code) ~created_by
       ~expires_at:
         (Option.get
            (Ptime.add_span (Ptime_clock.now ()) (Ptime.Span.of_int_s seconds))))

let revoke_path (l : Store.link_url) =
  Printf.sprintf "/users/%s/link-urls/%s/delete" l.user_id l.id

let usable env code =
  let+ l =
    Store.find_link_url env.store ~token_hash:(Crypto.hash_token code)
      ~now:(Ptime_clock.now ())
  in
  stored "link URL" l <> None

let check_absent what text sub =
  if contains text sub then Alcotest.failf "%s: %S in the page" what sub

let no_longer = "This link URL was already used or revoked, or it expired."

let user_page_tests =
  [
    test "only an owner opens a user's page" (fun env ->
        let* bob, _, bobs = add_user env ~email:bob_email Member in
        let* _, _, anns = add_user env ~email:"ann@example.com" No_access in
        let path = "/users/" ^ bob.id in
        let* bob_session, _ = ui_session env ~email:bob_email ~password:bobs in
        let* ann_session, _ =
          ui_session env ~email:"ann@example.com" ~password:anns
        in
        let* session, _ = log_in env in
        let* () =
          Lwt_list.iter_s
            (fun (what, session, path, status) ->
              let+ p = ui env ~session `GET path () in
              Alcotest.(check int) what status p.status;
              if session = ann_session then check_absent what p.text bob_email)
            [
              ("an owner", session, path, 200);
              ("an owner, no such user", session, "/users/nobody", 404);
              ("another user", ann_session, path, 403);
              ("a member, no such user", bob_session, "/users/nobody", 403);
            ]
        in
        let* p = ui env ~session:bob_session `GET path () in
        Alcotest.(check int) "the user" 403 p.status;
        let+ p = ui env `GET path () in
        Alcotest.(check int) "not logged in" 303 p.status;
        Alcotest.(check bool)
          "to log in" true
          (String.starts_with ~prefix:"/login" (Option.get p.location)));
    test "without a provider, a user's page has what is left of one" (fun env ->
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* owner = owner_id env in
        let* session, csrf = log_in env in
        let path = "/users/" ^ bob.id in
        let* p = ui env ~session `GET path () in
        List.iter
          (check_absent "nothing left" p.text)
          [ " accounts</h2>"; "Unused link URLs"; "Create link URL" ];
        List.iter
          (check_contains "the rest" p.text)
          [ "Change the role to Owner"; "Delete this user" ];
        let* _ =
          Lwt.map (stored "link")
            (Store.link_identity env.store ~user_id:bob.id
               ~issuer:"https://idp.test" ~subject:"bob-at-idp" ~email:None)
        in
        let* l = new_link_url env ~code:"left" owner bob in
        let* p = ui env ~session `GET path () in
        List.iter
          (check_contains "left" p.text)
          [
            "OIDC accounts</h2>";
            "bob-at-idp";
            "Unused link URLs</h2>";
            revoke_path l;
          ];
        check_absent "left" p.text "Create link URL";
        let* p = ui env ~session ~csrf `POST (revoke_path l) ~form:[] () in
        Alcotest.(check int) "revoked" 303 p.status;
        let* there = usable env "left" in
        Alcotest.(check bool) "gone" false there;
        let+ p = ui env ~session `GET path () in
        check_absent "after" p.text "Unused link URLs");
    test "an owner's own page" (fun env ->
        let* ann, _, password = add_user env ~email:"ann@example.com" Owner in
        let* session, csrf = ui_session env ~email:ann.email ~password in
        let path = "/users/" ^ ann.id in
        let* p = ui env ~session `GET path () in
        check_contains "you" p.text {|<span class="tag">You</span>|};
        check_contains "the question" p.text
          {|data-hx-confirm="Give up the owner role?|};
        check_absent "does not delete oneself" p.text (path ^ "/delete");
        let* other = owner_id env in
        let* p = ui env ~session `GET ("/users/" ^ other) () in
        check_absent "another's" p.text {|<span class="tag">You</span>|};
        check_contains "another's" p.text ("/users/" ^ other ^ "/delete");
        let+ p =
          ui env ~session ~csrf `POST (path ^ "/role")
            ~form:[ ("instance_role", "member"); ("from", "user") ]
            ()
        in
        Alcotest.(check (option string))
          "without the role" (Some "/vaults") p.location);
    test "a user's page has only their rows, and asks what Users asks"
      (fun env ->
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* ann, _, _ = add_user env ~email:"ann@example.com" Owner in
        let link (u : Store.user) subject =
          Lwt.map (stored "link")
            (Store.link_identity env.store ~user_id:u.id
               ~issuer:"https://idp.test" ~subject ~email:None)
        in
        let* _ = link bob "bob-at-idp" in
        let* _ = link ann "ann-at-idp" in
        let* bobs = new_link_url env ~code:"bob's" ann.id bob in
        let* anns = new_link_url env ~code:"ann's" ann.id ann in
        let* session, _ = log_in env in
        let+ p = ui env ~session `GET ("/users/" ^ ann.id) () in
        let also = "The 2 unused link URLs they created stop working too." in
        List.iter
          (check_contains "ann's" p.text)
          [
            "Role: Owner";
            "ann-at-idp";
            revoke_path anns;
            {|data-hx-confirm="Take the owner role from ann@example.com?|};
            "vaults and agents. " ^ also;
            {|data-hx-confirm="Delete the user ann@example.com? |} ^ also;
          ];
        List.iter (check_absent "bob's" p.text) [ "bob-at-idp"; bobs.id ]);
    test "Users counts the unused link URLs for each user" (fun env ->
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* ann, _, _ = add_user env ~email:"ann@example.com" Owner in
        let* owner = owner_id env in
        let* session, _ = log_in env in
        let check what ?lang expected =
          let+ p = ui env ~session ?lang `GET "/users" () in
          Alcotest.(check int) (what ^ ": status") 200 p.status;
          Alcotest.(check int)
            (what ^ ": in one row")
            (if expected = None then 0 else 1)
            (List.fold_left
               (fun n text -> n + count_of p.text text)
               0
               [ "unused link URL<"; "unused link URLs<"; " 件<" ]);
          Option.iter
            (fun n ->
              (* From bob's row to the next. *)
              let row = find_from p.text 0 ("/users/" ^ bob.id) in
              let row =
                String.sub p.text row (find_from p.text row "</tr>" - row)
              in
              check_contains what row (">" ^ n ^ "<"))
            expected
        in
        let* () = check "none" None in
        let* _ = new_link_url env ~code:"expired" ~seconds:(-1) owner bob in
        let* _ = new_link_url env ~code:"ann's" ann.id bob in
        let* () = check "by ann" (Some "1 unused link URL") in
        let* _ =
          Lwt.map (stored "role")
            (Store.set_instance_role env.store ann.id Member)
        in
        let* () = check "ann is a member" None in
        let* _ = new_link_url env ~code:"one" owner bob in
        let* () = check "one" (Some "1 unused link URL") in
        let* _ = new_link_url env ~code:"two" owner bob in
        let* () = check "two" (Some "2 unused link URLs") in
        check "Japanese" ~lang:"ja" (Some "未使用の結びつけ URL 2 件"));
    test "what is done on a user's page comes back to it" (fun env ->
        with_idp env (fun _ api ->
            let* bob, _, _ = add_user env ~email:bob_email Member in
            let* session, csrf = log_in env in
            let path = "/users/" ^ bob.id in
            let get path =
              let+ p = ui ~api_of:(fun _ -> api) env ~session `GET path () in
              Alcotest.(check int) path 200 p.status;
              p.text
            and post path form =
              ui ~api_of:(fun _ -> api) env ~session ~csrf `POST path ~form ()
            in
            let back what (p : page) =
              Alcotest.(check int) what 303 p.status;
              Alcotest.(check (option string)) what (Some path) p.location
            in
            let* text = get path in
            check_contains "none" text "No unused link URLs.";
            let* p = post (path ^ "/link-url") [] in
            Alcotest.(check int) "created" 200 p.status;
            check_contains "back" p.text
              (Printf.sprintf {|href="%s">Back to the user</a>|} path);
            let code = link_code p.text in
            let* l =
              Lwt.map (stored "list")
                (Store.list_link_urls env.store ~now:(Ptime_clock.now ()))
            in
            let l = List.hd l in
            let* text = get path in
            List.iter
              (check_contains "listed" text)
              [
                Printf.sprintf {|action="%s"|} (revoke_path l);
                "by owner@example.com<";
                "data-hx-confirm=\"Revoke the link URL that expires at 20";
                {|data-confirm-label="Revoke"|};
              ];
            let* p = post (revoke_path l) [] in
            back "revoked" p;
            let* text = get path in
            check_contains "none again" text "No unused link URLs.";
            let* p =
              go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
            in
            Alcotest.(check int) "no longer works" 410 p.status;
            (* The users page has the form of the role too. *)
            check_contains "the form" text
              {|<input type="hidden" name="from" value="user">|};
            let* p =
              post (path ^ "/role")
                [ ("instance_role", "no-access"); ("from", "user") ]
            in
            back "the role" p;
            let* p = post (path ^ "/role") [ ("instance_role", "member") ] in
            Alcotest.(check (option string))
              "the role, on the users page" (Some "/users") p.location;
            let* owner = owner_id env in
            let* () =
              Lwt_list.iter_s
                (fun (from, title) ->
                  let+ p =
                    post
                      ("/users/" ^ owner ^ "/role")
                      (("instance_role", "member") :: from)
                  in
                  Alcotest.(check int) title 200 p.status;
                  check_contains title p.text
                    "the last owner cannot stop being an owner";
                  check_contains title p.text ("<title>" ^ title))
                [ ([ ("from", "user") ], "owner@example.com"); ([], "Users") ]
            in
            let+ p = post (path ^ "/delete") [] in
            Alcotest.(check (option string))
              "deleted" (Some "/users") p.location));
    test "a link URL that no longer works is not revoked" (fun env ->
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* ann, _, _ = add_user env ~email:"ann@example.com" Member in
        let* owner = owner_id env in
        let* session, csrf = log_in env in
        let now = Ptime_clock.now () in
        let revoke path =
          events_of env (fun () -> ui env ~session ~csrf `POST path ~form:[] ())
        in
        let* used = new_link_url env ~code:"used" owner bob in
        let* _ =
          Lwt.map (stored "use")
            (Store.redeem_link_url env.store ~id:used.id ~now
               ~issuer:"https://idp.test" ~subject:"bob" ~email:None)
        in
        let* expired = new_link_url env ~code:"old" ~seconds:(-1) owner bob in
        let* revoked = new_link_url env ~code:"revoked" owner bob in
        let* p, events = revoke (revoke_path revoked) in
        Alcotest.(check int) "revoked" 303 p.status;
        check_events "revoked"
          [
            "user.link_url_delete owner@example.com ui_session user "
            ^ bob_email;
          ]
          events;
        let* anns = new_link_url env ~code:"ann's" owner ann in
        let* () =
          Lwt_list.iter_s
            (fun (what, l) ->
              let+ p, events = revoke (revoke_path l) in
              Alcotest.(check int) what 200 p.status;
              check_contains what p.text no_longer;
              check_contains what p.text ("<title>" ^ bob_email);
              check_events what [] events)
            [
              ("used", used);
              ("expired", expired);
              ("revoked twice", revoked);
              ("another user's", { anns with user_id = bob.id });
              ("unknown", { revoked with id = "unknown" });
            ]
        in
        let* p, events =
          revoke (revoke_path { anns with user_id = "nobody" })
        in
        Alcotest.(check int) "no such user" 404 p.status;
        check_events "no such user" [] events;
        let+ there = usable env "ann's" in
        Alcotest.(check bool) "ann's still works" true there);
    (* Another owner revokes it just before, or takes the role away. *)
    test "revoking needs the link URL, the role and the CSRF token at the save"
      (fun env ->
        let* ann, _, password = add_user env ~email:"ann@example.com" Owner in
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* owner = owner_id env in
        let* l = new_link_url env ~code:"bob's" owner bob in
        let* session, csrf = ui_session env ~email:ann.email ~password in
        let* _, others = log_in env in
        let* () =
          Lwt_list.iter_s
            (fun (what, csrf) ->
              let* p, events =
                events_of env (fun () ->
                    ui env ~session ?csrf `POST (revoke_path l) ~form:[] ())
              in
              Alcotest.(check int) what 403 p.status;
              check_events what [] events;
              let+ there = usable env "bob's" in
              Alcotest.(check bool) (what ^ ": still works") true there)
            [
              ("no CSRF token", None);
              ("the CSRF token of another session", Some others);
            ]
        in
        let after sql id =
          made_by env ann.email (fun () ->
              Test_db.while_locked env.store
                (fun (module C : Caqti_lwt.CONNECTION) ->
                  C.exec
                    Caqti_request.Infix.(
                      (Caqti_type.string ->. Caqti_type.unit) sql)
                    id)
                (ui env ~session ~csrf `POST (revoke_path l) ~form:[]))
        in
        let role =
          Printf.sprintf "UPDATE users SET instance_role = '%s' WHERE id = ?"
        in
        let* p, made = after (role "member") ann.id in
        Alcotest.(check int) "a member now" 403 p.status;
        Alcotest.check actions "a member now: recorded" [] made;
        let* there = usable env "bob's" in
        Alcotest.(check bool) "still works" true there;
        let* _ =
          Lwt.map (stored "role")
            (Store.set_instance_role env.store ann.id Owner)
        in
        let* p, made =
          after "DELETE FROM identity_link_urls WHERE id = ?" l.id
        in
        Alcotest.(check int) "revoked meanwhile" 200 p.status;
        check_contains "revoked meanwhile" p.text no_longer;
        Alcotest.check actions "revoked meanwhile: recorded" [] made;
        let* _ = new_link_url env ~code:"next" owner bob in
        let* next =
          Lwt.map (stored "list")
            (Store.list_link_urls env.store ~now:(Ptime_clock.now ()))
        in
        let+ p =
          ui env ~session ~csrf `POST (revoke_path (List.hd next)) ~form:[] ()
        in
        Alcotest.(check int) "an owner again" 303 p.status);
    test "the menus of a list say whose row they are in" (fun env ->
        with_idp env (fun _ api ->
            let* bob, _, _ = add_user env ~email:bob_email Member in
            let* owner = owner_id env in
            let link (u : string) subject =
              done_ "link"
                (Store.link_identity env.store ~user_id:u
                   ~issuer:"https://idp.test" ~subject ~email:None)
            in
            let* () = link bob.id "bob-at-idp" in
            let* () = link owner "owner-at-idp" in
            let* l = new_link_url env ~code:"bob's" owner bob in
            let expires =
              let rfc3339 = Ptime.to_rfc3339 ~tz_offset_s:0 l.expires_at in
              String.sub rfc3339 0 10 ^ " " ^ String.sub rfc3339 11 5
            in
            let* session, _ = log_in env in
            let users = "/users" and bobs = "/users/" ^ bob.id in
            Lwt_list.iter_s
              (fun (lang, path, names) ->
                let+ p =
                  ui ~api_of:(fun _ -> api) env ~session ~lang `GET path ()
                in
                List.iter
                  (fun name ->
                    check_contains path p.text
                      (Printf.sprintf {|aria-label="%s"|} name))
                  names)
              [
                ( "en",
                  users,
                  [ "Actions: owner@example.com"; "Actions: " ^ bob_email ] );
                ( "en",
                  bobs,
                  [ "Actions: bob-at-idp"; "Actions: Expires " ^ expires ] );
                ("en", "/account", [ "Actions: owner-at-idp" ]);
                ("ja", users, [ "操作: " ^ bob_email ]);
                ("ja", bobs, [ "操作: bob-at-idp"; "操作: 期限 " ^ expires ]);
              ]));
  ]

(* The unused link URLs in the Web API. *)
let link_url_api_tests =
  let revoke env ?(auth = Token env.token) id =
    call_json env ~auth `DELETE ("/api/v1/link-urls/" ^ id) ()
  in
  let id j = to_string (member "id" j) in
  [
    test "link URLs are listed in pages, oldest first" (fun env ->
        with_idp env (fun _ api ->
            let env = { env with api } in
            let* bob, _, _ = add_user env ~email:bob_email Member in
            let* ann, anns, _ = add_user env ~email:"ann@example.com" Owner in
            let create ?auth (u : Store.user) =
              let* () = Lwt_unix.sleep 0.002 in
              let+ r =
                call_json env ?auth `POST
                  (Printf.sprintf "/api/v1/users/%s/link-urls" u.id)
                  ()
              in
              expect "create" 201 r
            in
            let* owner = owner_id env in
            let* first = create bob in
            let* second = create ~auth:(Token anns) ann in
            let* _ = new_link_url env ~code:"expired" ~seconds:(-1) owner bob in
            let* third = create bob in
            let fields j = Yojson.Safe.Util.keys j |> List.sort compare in
            Alcotest.(check (list string))
              "created"
              [
                "created_at";
                "created_by";
                "email";
                "expires_at";
                "id";
                "url";
                "user_id";
              ]
              (fields first);
            Alcotest.(check (list string))
              "whose and by whom"
              [ ann.id; "ann@example.com"; "ann@example.com" ]
              (List.map
                 (fun k -> to_string (member k second))
                 [ "user_id"; "email"; "created_by" ]);
            Alcotest.(check (list string))
              "by the other owner"
              [ bob.id; bob_email; "owner@example.com" ]
              (List.map
                 (fun k -> to_string (member k first))
                 [ "user_id"; "email"; "created_by" ]);
            let time k j =
              match Ptime.of_rfc3339 (to_string (member k j)) with
              | Ok (x, _, _) -> x
              | Error _ -> Alcotest.failf "%s is not a time" k
            in
            Alcotest.(check (float 1.))
              "for a day" 86400.
              (Ptime.Span.to_float_s
                 (Ptime.diff (time "expires_at" first) (time "created_at" first)));
            (* As created, without the URL. *)
            let without_url = function
              | `Assoc l -> `Assoc (List.remove_assoc "url" l)
              | j -> j
            in
            let listed what query expected =
              let+ r = call_json env `GET ("/api/v1/link-urls" ^ query) () in
              let j = expect what 200 r in
              Alcotest.(check (list string))
                what
                (List.map
                   (fun j -> Yojson.Safe.to_string (without_url j))
                   expected)
                (List.map Yojson.Safe.to_string (items j));
              member "next_cursor" j
            in
            let* next = listed "all" "" [ first; second; third ] in
            Alcotest.(check bool) "no more" true (next = `Null);
            let* next = listed "first page" "?limit=2" [ first; second ] in
            (* Revoked between two pages. *)
            let* r = revoke env (id second) in
            ignore (expect "revoke" 204 r);
            let* next =
              listed "next page" ("?limit=2&cursor=" ^ to_string next) [ third ]
            in
            Alcotest.(check bool) "the last page" true (next = `Null);
            let* _ =
              Lwt.map (stored "role")
                (Store.set_instance_role env.store ann.id Member)
            in
            let+ _ = listed "after" "" [ first; third ] in
            ()));
    test "a link URL is revoked once in the API" (fun env ->
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* ann, anns, password =
          add_user env ~email:"ann@example.com" Owner
        in
        let* owner = owner_id env in
        let not_found what r =
          let j = expect what 404 r in
          Alcotest.(check (pair string string))
            what ("not_found", "link URL")
            (to_string (member "error" j), to_string (member "message" j))
        in
        let* l = new_link_url env ~code:"one" owner bob in
        let* r, events = events_of env (fun () -> revoke env l.id) in
        ignore (expect "revoke" 204 r);
        check_events "recorded"
          [
            "user.link_url_delete owner@example.com api_token user " ^ bob_email;
          ]
          events;
        let* expired = new_link_url env ~code:"old" ~seconds:(-1) owner bob in
        let* used = new_link_url env ~code:"used" owner bob in
        let* _ =
          Lwt.map (stored "use")
            (Store.redeem_link_url env.store ~id:used.id
               ~now:(Ptime_clock.now ()) ~issuer:"https://idp.test"
               ~subject:"bob" ~email:None)
        in
        let* () =
          Lwt_list.iter_s
            (fun (what, id) ->
              let+ r, events = events_of env (fun () -> revoke env id) in
              not_found what r;
              check_events what [] events)
            [
              ("twice", l.id);
              ("expired", expired.id);
              ("used", used.id);
              ("unknown", "unknown");
            ]
        in
        (* Two owners at once, in the API and on the user's page. *)
        let* session, csrf = ui_session env ~email:ann.email ~password in
        let in_api auth (l : Store.link_url) =
          let+ status, _ = revoke env ~auth l.id in
          status = 204
        and in_ui l =
          let+ p = ui env ~session ~csrf `POST (revoke_path l) ~form:[] () in
          p.status = 303
        in
        Lwt_list.iter_s
          (fun (what, one, other) ->
            let* l = new_link_url env ~code:what owner bob in
            let+ (a, b), events =
              events_of env (fun () -> Lwt.both (one l) (other l))
            in
            Alcotest.(check int)
              (what ^ ": one succeeds") 1
              (List.length (List.filter Fun.id [ a; b ]));
            Alcotest.(check int) (what ^ ": one record") 1 (List.length events))
          [
            ("both in the API", in_api (Token env.token), in_api (Token anns));
            ("in the API and on the page", in_api (Token env.token), in_ui);
          ]);
    test "link URLs answer as agent tokens do to who may not revoke them"
      (fun env ->
        let* _, anns, _ = add_user env ~email:"ann@example.com" Member in
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* owner = owner_id env in
        let* l = new_link_url env ~code:"bob's" owner bob in
        let token = Crypto.new_token Crypto.Agent in
        let* agent =
          Lwt.map (stored "agent")
            (Store.create_agent env.store ~name:"bot" ~description:"")
        in
        let* k =
          Lwt.map (stored "agent token")
            (Store.create_agent_token env.store ~agent_id:agent.id ~name:"prod"
               ~token_hash:(Crypto.hash_token token) ~created_by:owner
               ~expires_at:None)
        in
        let* () =
          Lwt_list.iter_s
            (fun (who, auth) ->
              Lwt_list.iter_s
                (fun (meth, mine, like) ->
                  let* answer = call_json env ~auth meth mine () in
                  let+ expected = call_json env ~auth meth like () in
                  Alcotest.(check (pair int string))
                    (who ^ ", " ^ mine)
                    (fst expected, Yojson.Safe.to_string (snd expected))
                    (fst answer, Yojson.Safe.to_string (snd answer));
                  Alcotest.(check bool)
                    who true
                    (List.mem (fst answer) [ 401; 403 ]))
                [
                  (`GET, "/api/v1/link-urls", "/api/v1/agents/bot/tokens");
                  ( `DELETE,
                    "/api/v1/link-urls/" ^ l.id,
                    "/api/v1/agents/bot/tokens/" ^ k.id );
                ])
            [
              ("a member", Token anns);
              ("nobody", Anonymous);
              ("an agent token", Token token);
              ("a made-up token", Token "made up");
            ]
        in
        let* there = usable env "bob's" in
        Alcotest.(check bool) "still works" true there;
        let* mine = revoke env "unknown" in
        let+ like =
          call_json env `DELETE "/api/v1/agents/bot/tokens/unknown" ()
        in
        Alcotest.(check (pair int string))
          "no such one"
          (fst like, to_string (member "error" (snd like)))
          (fst mine, to_string (member "error" (snd mine))));
    (* Saved by another server just before. *)
    test "revoking in the API needs the role and the link URL at the save"
      (fun env ->
        let* ann, token, _ = add_user env ~email:"ann@example.com" Owner in
        let* bob, _, _ = add_user env ~email:bob_email Member in
        let* owner = owner_id env in
        let* l = new_link_url env ~code:"bob's" owner bob in
        let after sql id =
          made_by env ann.email (fun () ->
              Test_db.while_locked env.store
                (fun (module C : Caqti_lwt.CONNECTION) ->
                  C.exec
                    Caqti_request.Infix.(
                      (Caqti_type.string ->. Caqti_type.unit) sql)
                    id)
                (fun () -> revoke env ~auth:(Token token) l.id))
        in
        let refused what status (r, made) =
          ignore (expect what status r);
          Alcotest.check actions (what ^ ": recorded") [] made;
          let+ there = usable env "bob's" in
          Alcotest.(check bool) (what ^ ": still works") true there
        in
        let* r =
          after "UPDATE users SET instance_role = 'member' WHERE id = ?" ann.id
        in
        let* () = refused "a member now" 403 r in
        let* _ =
          Lwt.map (stored "role")
            (Store.set_instance_role env.store ann.id Owner)
        in
        let* r, made =
          after "DELETE FROM identity_link_urls WHERE id = ?" l.id
        in
        ignore (expect "revoked meanwhile" 404 r);
        Alcotest.check actions "revoked meanwhile: recorded" [] made;
        Lwt.return_unit);
  ]

(* Revoking an unused link URL, on the user's page and in the API. *)
let revoke_link_url_tests =
  List.concat_map
    (fun (name, auth, revoke) ->
      [
        test ("a revoked link URL links nobody, " ^ name) (fun env ->
            with_idp env (fun idp api ->
                let* bob, _, _ = add_user env ~email:bob_email Member in
                let* owner = owner_id env in
                let* opened = new_link_url env ~code:"opened" owner bob in
                let* unopened = new_link_url env ~code:"unopened" owner bob in
                let* _ = new_link_url env ~code:"kept" owner bob in
                let open_url code =
                  go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
                in
                let* at_provider = open_url "opened" in
                Alcotest.(check int) "to the provider" 303 at_provider.status;
                let* revoke = revoke env in
                let* () =
                  Lwt_list.iter_s
                    (fun (l : Store.link_url) ->
                      let+ (), events = events_of env (fun () -> revoke l) in
                      check_events "recorded"
                        [
                          Printf.sprintf
                            "user.link_url_delete owner@example.com %s user %s"
                            auth bob_email;
                        ]
                        events;
                      let e : Store.audit_event = List.hd events in
                      Alcotest.(check (option string))
                        "the user" (Some bob.id) e.event_target_id;
                      Alcotest.(check string)
                        "what it says"
                        (Printf.sprintf {|{"expires_at":"%s"}|}
                           (Ptime.to_rfc3339 ~tz_offset_s:0 l.expires_at))
                        (Yojson.Safe.to_string e.event_changes))
                    [ opened; unopened ]
                in
                let refused what (p : page) =
                  Alcotest.(check int) what 410 p.status;
                  Alcotest.(check (option string))
                    (what ^ ": no session") None p.cookie;
                  check_contains what p.text "This link URL no longer works."
                in
                let* p =
                  callback env api idp ~subject:"bob-at-idp" at_provider
                in
                refused "at the provider" p;
                let* p = open_url "unopened" in
                refused "not opened yet" p;
                let* ids =
                  Lwt.map (stored "identities")
                    (Store.list_identities ~user_id:bob.id env.store)
                in
                Alcotest.(check int) "not linked" 0 (List.length ids);
                let* p = open_url "kept" in
                let+ p = callback env api idp ~subject:"bob-at-idp" p in
                Alcotest.(check int) "another one" 200 p.status));
      ])
    [
      ( "on the user's page",
        "ui_session",
        fun env ->
          let+ session, csrf = log_in env in
          fun l ->
            let+ p = ui env ~session ~csrf `POST (revoke_path l) ~form:[] () in
            Alcotest.(check int) "revoked" 303 p.status );
      ( "in the API",
        "api_token",
        fun env ->
          Lwt.return (fun (l : Store.link_url) ->
              let+ r = call_json env `DELETE ("/api/v1/link-urls/" ^ l.id) () in
              ignore (expect "revoked" 204 r)) );
    ]
  @ [
      test "the code of a link URL is shown once, and written nowhere"
        (fun env ->
          with_idp env (fun _ api ->
              let* bob, _, _ = add_user env ~email:bob_email Member in
              let* ((code, texts), events), logs =
                logged (fun () ->
                    events_of env (fun () ->
                        let* session, csrf = log_in env in
                        let ui = ui ~api_of:(fun _ -> api) env ~session in
                        let* p =
                          ui ~csrf `POST
                            (Printf.sprintf "/users/%s/link-url" bob.id)
                            ~form:[] ()
                        in
                        let code = link_code p.text in
                        let pages () =
                          Lwt_list.map_s
                            (fun path ->
                              let+ p = ui `GET path () in
                              Alcotest.(check int) path 200 p.status;
                              p.text)
                            [ "/users"; "/users/" ^ bob.id; "/audit" ]
                        in
                        let* before = pages () in
                        let* l =
                          Lwt.map (stored "list")
                            (Store.list_link_urls env.store
                               ~now:(Ptime_clock.now ()))
                        in
                        let* p =
                          ui ~csrf `POST (revoke_path (List.hd l)) ~form:[] ()
                        in
                        Alcotest.(check int) "revoked" 303 p.status;
                        let+ after = pages () in
                        (code, before @ after)))
              in
              let secrets = [ code; Crypto.hash_token code ] in
              check_no_secrets "record" secrets events;
              Alcotest.(check bool)
                "both are recorded" true
                (List.for_all
                   (fun action ->
                     List.exists
                       (fun (e : Store.audit_event) -> e.event_action = action)
                       events)
                   [ "user.link_url"; "user.link_url_delete" ]);
              check_contains "logs" logs "user.link_url_delete";
              List.iter
                (fun s ->
                  List.iter (fun text -> check_absent "page" text s) texts;
                  check_absent "logs" logs s)
                secrets;
              Lwt.return_unit));
      test "the code of a link URL is only in the answer that creates it"
        (fun env ->
          with_idp env (fun _ api ->
              let env = { env with api } in
              let* bob, _, _ = add_user env ~email:bob_email Member in
              let* ((code, answers), events), logs =
                logged (fun () ->
                    events_of env (fun () ->
                        let* r =
                          call_json env `POST
                            (Printf.sprintf "/api/v1/users/%s/link-urls" bob.id)
                            ()
                        in
                        let j = expect "create" 201 r in
                        let url = to_string (member "url" j) in
                        let code = List.nth (String.split_on_char '#' url) 1 in
                        let answer (meth, path) =
                          let+ status, text = call env meth path () in
                          Alcotest.(check bool) path true (status < 300);
                          text
                        in
                        let+ answers =
                          Lwt_list.map_s answer
                            [
                              (`GET, "/api/v1/link-urls");
                              (`GET, "/api/v1/users/" ^ bob.id);
                              ( `DELETE,
                                "/api/v1/link-urls/" ^ to_string (member "id" j)
                              );
                              (`GET, "/api/v1/audit");
                            ]
                        in
                        (code, answers)))
              in
              let secrets = [ code; Crypto.hash_token code ] in
              check_no_secrets "record" secrets events;
              check_contains "logs" logs "user.link_url_delete";
              List.iter
                (fun s ->
                  List.iter (fun text -> check_absent "answer" text s) answers;
                  check_absent "logs" logs s)
                secrets;
              Lwt.return_unit));
    ]

(* Revoking an API token of one's own, in the API and on the account page. *)
let token_link_url_tests =
  let maker = "maker@example.com" in
  let new_token env ?expires_at (u : Store.user) =
    let token = Crypto.new_token Crypto.Api in
    let+ (k : Store.api_token) =
      Lwt.map (stored "token")
        (Store.create_api_token env.store ~user_id:u.id ~name:"another"
           ~token_hash:(Crypto.hash_token token) ~expires_at)
    in
    (token, k.id)
  in
  let in_api env auth id =
    let+ status, _ =
      call_json env ~auth:(Token auth) `DELETE ("/api/v1/tokens/" ^ id) ()
    in
    status
  and on_page env (session, csrf) id =
    let+ p =
      ui env ~session ~csrf `POST
        (Printf.sprintf "/account/tokens/%s/delete" id)
        ~form:[] ()
    in
    p.status
  in
  List.map
    (fun (name, auth, revoked, revoke) ->
      test ("revoking an API token ends one's unused link URLs: " ^ name)
        (fun env ->
          with_idp env (fun idp api ->
              let* u, token, password = add_user env ~email:maker Owner in
              let* id = api_token_id env u in
              let* another, _ = new_token env u in
              let* bob, _, _ = add_user env ~email:bob_email Member in
              let* carol, _, _ =
                add_user env ~email:"carol@example.com" Member
              in
              let* first = owner env in
              let* theirs = api_token_id env first in
              let* session = ui_session env ~email:maker ~password in
              let revoke = revoke env ~token ~another ~session in
              let open_url code =
                go env api `POST "/oidc/link" ~form:[ ("code", code) ] ()
              in
              let refused what (p : page) =
                Alcotest.(check int) what 410 p.status;
                Alcotest.(check (option string))
                  (what ^ ": no session") None p.cookie
              in
              let* _ = new_link_url env ~code:"used" u.id carol in
              let* p = open_url "used" in
              let* p = callback env api idp ~subject:"carol-at-idp" p in
              Alcotest.(check int) "used" 200 p.status;
              let* _ = new_link_url env ~code:"opened" u.id bob in
              let* _ = new_link_url env ~code:"unopened" u.id carol in
              let* _ = new_link_url env ~code:"another's" first.id u in
              let answers what token status =
                let+ r =
                  call_json env ~auth:(Token token) `GET "/api/v1/tokens" ()
                in
                ignore (expect what status r)
              in
              let still_there what =
                let+ l =
                  Lwt_list.map_s (usable env)
                    [ "opened"; "unopened"; "another's" ]
                in
                Alcotest.(check (list bool)) what [ true; true; true ] l
              in
              (* One that only expired. *)
              let* expired, _ =
                new_token env u
                  ?expires_at:
                    (Ptime.sub_span (Ptime_clock.now ()) (Ptime.Span.of_int_s 1))
              in
              let* (), events =
                events_of env (fun () -> answers "expired" expired 401)
              in
              check_events "expired" [] events;
              let* () = still_there "expired" in
              let* () =
                Lwt_list.iter_s
                  (fun (what, id) ->
                    let* status, events = events_of env (fun () -> revoke id) in
                    Alcotest.(check int) what 404 status;
                    check_events what [] events;
                    still_there what)
                  [ ("unknown", "unknown"); ("another user's", theirs) ]
              in
              let* at_provider = open_url "opened" in
              Alcotest.(check int) "to the provider" 303 at_provider.status;
              let* status, events = events_of env (fun () -> revoke id) in
              Alcotest.(check int) "revoked" revoked status;
              Alcotest.(check (list string))
                "recorded"
                [
                  Printf.sprintf "token.delete %s %s api_token -" maker auth;
                  Printf.sprintf "user.link_url_delete %s %s user %s" maker auth
                    bob_email;
                  Printf.sprintf
                    "user.link_url_delete %s %s user carol@example.com" maker
                    auth;
                ]
                (List.sort compare (List.map summary events));
              let* p = callback env api idp ~subject:"bob-at-idp" at_provider in
              refused "at the provider" p;
              let* p = open_url "unopened" in
              refused "not opened yet" p;
              let* p = open_url "another's" in
              let* p = callback env api idp ~subject:"maker-at-idp" p in
              Alcotest.(check int) "another owner's" 200 p.status;
              let* p = oidc_login env api idp ~subject:"carol-at-idp" in
              Alcotest.(check int) "carol logs in" 200 p.status;
              let* () = answers "the token" token 401 in
              let* () = answers "their other token" another 200 in
              let+ p = ui env ~session:(fst session) `GET "/account" () in
              Alcotest.(check int) "the UI session" 200 p.status)))
    [
      ( "in the API, with the token itself",
        "api_token",
        204,
        fun env ~token ~another:_ ~session:_ -> in_api env token );
      ( "in the API, with another token",
        "api_token",
        204,
        fun env ~token:_ ~another ~session:_ -> in_api env another );
      ( "on the account page",
        "ui_session",
        303,
        fun env ~token:_ ~another:_ ~session -> on_page env session );
    ]
  @ [
      test "link URLs stay when revoking the API token is refused" (fun env ->
          let* u, _, password = add_user env ~email:maker Owner in
          let* id = api_token_id env u in
          let* another, another_id = new_token env u in
          let* ((session, _) as with_csrf) =
            ui_session env ~email:maker ~password
          in
          let* _ = new_link_url env ~code:"unused" u.id u in
          let after sql arg request =
            let* () =
              done_ sql
                (Store.in_transaction env.store
                   (fun (module C : Caqti_lwt.CONNECTION) ->
                     C.exec
                       Caqti_request.Infix.(
                         (Caqti_type.string ->. Caqti_type.unit) sql)
                       arg))
            in
            request ()
          in
          Lwt_list.iter_s
            (fun (what, expected, request) ->
              let* status, made = made_by env maker request in
              Alcotest.(check int) what expected status;
              Alcotest.check actions (what ^ ": recorded") [] made;
              let* there = usable env "unused" in
              Alcotest.(check bool) (what ^ ": still works") true there;
              let+ l = Store.list_api_tokens env.store ~user_id:u.id in
              Alcotest.(check bool)
                (what ^ ": the token") true
                (List.exists
                   (fun (k : Store.api_token) -> k.id = id)
                   (stored "tokens" l)))
            [
              ( "no CSRF token",
                403,
                fun () ->
                  let+ p =
                    ui env ~session `POST
                      (Printf.sprintf "/account/tokens/%s/delete" id)
                      ~form:[] ()
                  in
                  p.status );
              ( "a UI session that ended",
                303,
                fun () ->
                  after "DELETE FROM ui_sessions WHERE user_id = ?" u.id
                    (fun () -> on_page env with_csrf id) );
              ( "a revoked token",
                401,
                fun () ->
                  after "DELETE FROM api_tokens WHERE id = ?" another_id
                    (fun () -> in_api env another id) );
            ]);
      test "the confirmation of revoking an API token counts the link URLs"
        (fun env ->
          let* u, _, password = add_user env ~email:maker Owner in
          let* first = owner_id env in
          let* session, _ = ui_session env ~email:maker ~password in
          let check what ?lang text =
            let+ p = ui env ~session ?lang `GET "/account" () in
            check_contains what p.text
              (Printf.sprintf {|data-hx-confirm="%s"|} text)
          in
          let* _ = new_link_url env ~code:"expired" ~seconds:(-1) u.id u in
          let* _ = new_link_url env ~code:"another's" first u in
          let* () = check "none" "Revoke the token test?" in
          let* _ = new_link_url env ~code:"one" u.id u in
          let* () =
            check "one"
              "Revoke the token test? The unused link URL you created stops \
               working too."
          in
          let* _ = new_link_url env ~code:"two" u.id u in
          let* () =
            check "two"
              "Revoke the token test? The 2 unused link URLs you created stop \
               working too."
          in
          check "Japanese" ~lang:"ja"
            "トークン test を失効させますか？ あなたが作った未使用の結びつけ URL（2 件）も使えなくなります。");
    ]

let new_user email =
  `Assoc
    [
      ("email", `String email);
      ("password", `String "a long password 1");
      ("instance_role", `String "owner");
    ]

let users env =
  let+ l = Store.list_users env.store in
  List.map (fun (u : Store.user) -> u.email) (stored "users" l)
  |> List.sort compare

(* The agent "bot" on the vault "main", with a session and a run token that
   the first owner made there, and the vault "other": [u] is a member of
   both. *)
type for_handlers = { main : Store.vault; session : string; run_token : string }

let for_handlers env (u : Store.user) =
  let vault name =
    let* v = Store.create_vault env.store ~name ~policy:Deny in
    let v = stored "vault" v in
    let+ () =
      done_ "member"
        (Store.set_member env.store ~vault_id:v.id ~user_id:u.id
           ~role:Role.Member ~created_by:None)
    in
    v
  in
  let* main = vault "main" in
  let* _ = vault "other" in
  let* agent = Store.create_agent env.store ~name:"bot" ~description:"" in
  let agent_id = (stored "agent" agent).id in
  let* () = done_ "grant" (Store.grant env.store ~agent_id ~vault_id:main.id) in
  let* owner = owner_id env in
  let* () =
    done_ "owner"
      (Store.set_member env.store ~vault_id:main.id ~user_id:owner
         ~role:Role.Admin ~created_by:None)
  in
  let now = Ptime_clock.now () in
  let expires_at = Option.get (Ptime.add_span now (Ptime.Span.of_int_s 3600)) in
  let* s =
    Store.create_session env.store ~max_active:10 ~agent_id ~vault_id:main.id
      ~token_hash:"a session" ~created_by:(Some owner) ~now ~expires_at
  in
  let+ r =
    Store.create_run_token env.store ~name:"theirs" ~agent_id ~vault_id:main.id
      ~token_hash:"a run token" ~created_by:(Some owner) ~expires_at:None
  in
  {
    main;
    session = (stored "session" s).id;
    run_token = (stored "run token" r).id;
  }

let on_main =
  " WHERE user_id = ? AND vault_id = (SELECT id FROM vaults WHERE name = \
   'main')"

let left_main = "DELETE FROM vault_members" ^ on_main
let proxy_of_main = "UPDATE vault_members SET role = 'proxy'" ^ on_main
let same_role = "UPDATE vault_members SET role = role" ^ on_main

(* What [u] gets, and is recorded for, when another server saves each of the
   changes just before: a refusal and nothing; then, with the same role as
   before, [saved] and a record. [prepare] gives the request. *)
let after_each env (f : for_handlers) (u : Store.user) what refusals ~saved
    ~status ~text prepare =
  let go sql =
    let* () =
      done_ "member"
        (Store.set_member env.store ~vault_id:f.main.id ~user_id:u.id
           ~role:Role.Member ~created_by:None)
    in
    let* request = prepare () in
    made_by env u.email (fun () ->
        Test_db.while_locked env.store
          (fun (module C : Caqti_lwt.CONNECTION) ->
            C.exec
              Caqti_request.Infix.((Caqti_type.string ->. Caqti_type.unit) sql)
              u.id)
          request)
  in
  let* () =
    Lwt_list.iter_s
      (fun (sql, expected, message) ->
        let+ r, made = go sql in
        Alcotest.(check int) (what ^ ", " ^ sql) expected (status r);
        check_contains what (text r) message;
        Alcotest.check actions (what ^ ": recorded") [] made)
      refusals
  in
  let+ r, made = go same_role in
  Alcotest.(check int) (what ^ ": saved") saved (status r);
  Alcotest.(check bool) (what ^ ": recorded") true (made <> [])

(* [call] runs a handler of a route that needs its caller to manage an agent:
   a write without that need fails, and leaves nothing. *)
let writes_with_its_need env call =
  let email = "ann@example.com" in
  let* _, token, password = add_user env ~email Member in
  let* session = ui_session env ~email ~password in
  let* agent = Store.create_agent env.store ~name:"bot" ~description:"" in
  let need = Store.Manages (stored "agent" agent).id in
  let write name () =
    let+ () = done_ name (Store.create_vault env.store ~name ~policy:Deny) in
    Dream.response ~status:`No_Content ""
  in
  let run write =
    made_by env email (fun () ->
        Lwt.catch
          (fun () ->
            let+ resp = call ~token ~session write in
            Some (Dream.status_to_int (Dream.status resp)))
          (function
            | Invalid_argument _ -> Lwt.return_none | e -> Lwt.reraise e))
  in
  let* answer, made = run (write "without") in
  Alcotest.(check (option int)) "without the need" None answer;
  Alcotest.check actions "without: recorded" [] made;
  let* answer, made = run (fun () -> Store.requiring need (write "with")) in
  Alcotest.(check (option int)) "with the need" (Some 204) answer;
  Alcotest.check actions "with: recorded" [ "vault.create" ] made;
  let+ vaults = Store.list_vaults env.store in
  Alcotest.(check (list string))
    "saved" [ "with" ]
    (List.map (fun (v : Store.vault) -> v.name) (stored "vaults" vaults))

let access_tests =
  let ann = "ann@example.com" in
  let no_change () = Lwt.return_unit in
  (* What may happen to an owner's access, and the answer after it. *)
  let owner_changes env (u : Store.user) =
    [
      ( "another role",
        (403, "this needs the owner role on the instance"),
        fun () -> done_ "role" (Store.set_instance_role env.store u.id Member)
      );
      ( "no user",
        (401, "an API token is required"),
        fun () -> done_ "delete" (Store.delete_user env.store u.id) );
      ( "no token",
        (401, "an API token is required"),
        fun () ->
          let* id = api_token_id env u in
          done_ "revoke" (Store.delete_api_token env.store ~user_id:u.id id) );
    ]
  in
  let refused what (status, message) (got, j) =
    let j = expect what status (got, j) in
    Alcotest.(check string)
      (what ^ ": message") message
      (to_string (member "message" j))
  in
  let vault env name =
    Lwt.map (stored "vault") (Store.create_vault env.store ~name ~policy:Deny)
  in
  let set_role env (v : Store.vault) (u : Store.user) role =
    done_ "member"
      (Store.set_member env.store ~vault_id:v.id ~user_id:u.id ~role
         ~created_by:None)
  in
  let leave env (v : Store.vault) (u : Store.user) () =
    done_ "leave"
      (Store.remove_member env.store ~vault_id:v.id ~user_id:u.id
         ~now:(Ptime_clock.now ()))
  in
  [
    test "an owner's API changes need the role, the user and the token"
      (fun env ->
        Lwt_list.iter_s
          (fun i ->
            let* u, token, _ = add_user env ~email:ann Owner in
            let what, answer, change = List.nth (owner_changes env u) i in
            let* before = users env in
            let* r, made =
              made_by env ann (fun () ->
                  api_during env ~token `POST "/api/v1/users"
                    (new_user "new@example.com")
                    change)
            in
            refused what answer r;
            Alcotest.check actions (what ^ ": recorded") [] made;
            let* after = users env in
            Alcotest.(check bool)
              (what ^ ": no new user") true
              (List.for_all (fun e -> List.mem e before) after);
            let* found = Store.get_user env.store u.id in
            if Result.is_ok found then
              done_ "delete" (Store.delete_user env.store u.id)
            else Lwt.return_unit)
          [ 0; 1; 2 ]);
    test "an owner's API changes are saved while nothing changes" (fun env ->
        let* u, token, _ = add_user env ~email:ann Owner in
        let* r, made =
          made_by env ann (fun () ->
              api_during env ~token `POST "/api/v1/users"
                (new_user "new@example.com")
                no_change)
        in
        let _ = expect "user" 201 r in
        Alcotest.check actions "recorded" [ "user.create" ] made;
        (* Another change of the user, that takes nothing away. *)
        let* r =
          api_during env ~token `PATCH "/api/v1/settings"
            (`Assoc [ ("audit_retention_days", `Int 400) ])
            (fun () -> set_password env u "another password")
        in
        ignore (expect "settings" 200 r);
        Lwt.return_unit);
    test "a user who is no longer an owner does not set roles" (fun env ->
        let* u, token, _ = add_user env ~email:ann Owner in
        let* r, made =
          made_by env ann (fun () ->
              api_during env ~token `PATCH ("/api/v1/users/" ^ u.id)
                (`Assoc [ ("instance_role", `String "owner") ])
                (fun () ->
                  done_ "role" (Store.set_instance_role env.store u.id Member)))
        in
        refused "role" (403, "this needs the owner role on the instance") r;
        Alcotest.check actions "recorded" [] made;
        let+ u = Store.get_user env.store u.id in
        Alcotest.(check bool)
          "a member" true
          ((stored "user" u).instance_role = Role.Member));
    test "the settings are saved together, or none" (fun env ->
        let* u, token, _ = add_user env ~email:ann Owner in
        let* r, made =
          made_by env ann (fun () ->
              api_during env ~token `PATCH "/api/v1/settings"
                (`Assoc
                   [
                     ("log_retention_days", `Int 3);
                     ("audit_retention_days", `Int 400);
                   ])
                (fun () ->
                  done_ "role" (Store.set_instance_role env.store u.id Member)))
        in
        refused "settings" (403, "this needs the owner role on the instance") r;
        Alcotest.check actions "recorded" [] made;
        let+ r = call_json env `GET "/api/v1/settings" () in
        let j = expect "settings" 200 r in
        Alcotest.(check bool)
          "kept" true
          (member "log_retention_days" j <> `Int 3
          && member "audit_retention_days" j <> `Int 400));
    test "a revoked token makes no token" (fun env ->
        let* u, token, _ = add_user env ~email:ann Member in
        let* r =
          api_during env ~token `POST "/api/v1/tokens"
            (`Assoc [ ("name", `String "second") ])
            (fun () ->
              let* id = api_token_id env u in
              done_ "revoke" (Store.delete_api_token env.store ~user_id:u.id id))
        in
        refused "token" (401, "an API token is required") r;
        let+ l = Store.list_api_tokens env.store ~user_id:u.id in
        Alcotest.(check int) "no token" 0 (List.length (stored "tokens" l)));
    test "a vault's API changes need the role on the vault" (fun env ->
        let* u, token, _ = add_user env ~email:ann Member in
        let* v = vault env "main" in
        let credential = `Assoc [ ("value", `String "a value") ] in
        let calls =
          [
            ( `PUT,
              "/api/v1/vaults/main/credentials/TOKEN",
              credential,
              204,
              Role.Member );
            ( `POST,
              "/api/v1/vaults/main/services",
              `Assoc
                [
                  ("name", `String "example");
                  ("host", `String "api.example.com");
                  ("auth", `Assoc [ ("type", `String "none") ]);
                ],
              201,
              Role.Member );
            ( `PUT,
              "/api/v1/vaults/main/members/" ^ ann,
              `Assoc [ ("role", `String "member") ],
              200,
              Role.Admin );
            ( `PATCH,
              "/api/v1/vaults/main",
              `Assoc [ ("unmatched_host_policy", `String "passthrough") ],
              200,
              Role.Admin );
          ]
        in
        Lwt_list.iter_s
          (fun (meth, target, body, status, role) ->
            let* () = set_role env v u role in
            let go change =
              made_by env ann (fun () ->
                  api_during env ~token meth target body change)
            in
            let* r, made = go (leave env v u) in
            let _ = expect (target ^ ", not a member") 404 r in
            Alcotest.check actions (target ^ ": recorded") [] made;
            let* () = set_role env v u role in
            let* r, made = go (fun () -> set_role env v u Role.Proxy) in
            let _ = expect (target ^ ", a proxy") 403 r in
            Alcotest.check actions (target ^ ": recorded") [] made;
            let* () = set_role env v u role in
            let+ r, made = go no_change in
            let _ = expect target status r in
            Alcotest.(check int)
              (target ^ ": recorded once")
              1 (List.length made))
          calls);
    test "a vault that takes the name of another is not changed" (fun env ->
        let* u, token, _ = add_user env ~email:ann Member in
        let* v = vault env "main" in
        let* () = set_role env v u Role.Admin in
        let* r =
          api_during env ~token `PATCH "/api/v1/vaults/main"
            (`Assoc [ ("unmatched_host_policy", `String "passthrough") ])
            (fun () ->
              let* () =
                done_ "rename"
                  (Store.update_vault env.store ~vault_id:v.id ~name:"old" ())
              in
              Lwt.map ignore (vault env "main"))
        in
        ignore r;
        let+ other = Store.get_vault env.store "main" in
        Alcotest.(check bool)
          "the other vault" true
          ((stored "vault" other).policy = Deny));
    test "a session made with a run token has the names as they are now"
      (fun env ->
        let* v = vault env "main" in
        let* (agent : Store.agent) =
          Lwt.map (stored "agent")
            (Store.create_agent env.store ~name:"bot" ~description:"")
        in
        let* () =
          done_ "grant"
            (Store.grant env.store ~agent_id:agent.id ~vault_id:v.id)
        in
        let* u, _, _ = add_user env ~email:ann Member in
        let* () = set_role env v u Role.Proxy in
        let token = Crypto.new_token Crypto.Run in
        let* _ =
          Lwt.map (stored "run token")
            (Store.create_run_token env.store ~name:"mine" ~agent_id:agent.id
               ~vault_id:v.id ~token_hash:(Crypto.hash_token token)
               ~created_by:(Some u.id) ~expires_at:None)
        in
        let+ r =
          api_during env ~token `POST "/api/v1/sessions" (`Assoc []) (fun () ->
              let* () =
                done_ "rename the vault"
                  (Store.update_vault env.store ~vault_id:v.id ~name:"new-main"
                     ())
              in
              done_ "rename the agent"
                (Store.update_agent env.store ~agent_id:agent.id ~name:"new-bot"
                   ()))
        in
        let s = expect "session" 201 r in
        let has k = to_string (member k s) in
        Alcotest.(check string) "vault" "new-main" (has "vault");
        Alcotest.(check string) "agent" "new-bot" (has "agent");
        Alcotest.(check string)
          "proxy URL"
          (Printf.sprintf "http://%s:new-main@127.0.0.1:14322" (has "token"))
          (has "proxy_url"));
    test
      "making a session, a run token or a proposal needs the vault and the \
       token" (fun env ->
        let* u, token, _ = add_user env ~email:ann Member in
        let* v = vault env "main" in
        let* () = set_role env v u Role.Member in
        let* agent =
          Lwt.map (stored "agent")
            (Store.create_agent env.store ~name:"bot" ~description:"")
        in
        let* () =
          done_ "grant"
            (Store.grant env.store ~agent_id:agent.id ~vault_id:v.id)
        in
        let where = [ ("agent", `String "bot"); ("vault", `String "main") ] in
        let create = `Assoc (("name", `String "ci") :: where) in
        let* () =
          Lwt_list.iter_s
            (fun (target, body) ->
              let* () = set_role env v u Role.Member in
              let* r, made =
                made_by env ann (fun () ->
                    api_during env ~token `POST target body (leave env v u))
              in
              let _ = expect target 422 r in
              Alcotest.check actions (target ^ ": recorded") [] made;
              let* () = set_role env v u Role.Member in
              let+ r = api_during env ~token `POST target body no_change in
              ignore (expect target 201 r))
            [
              ("/api/v1/sessions", `Assoc where); ("/api/v1/run-tokens", create);
            ]
        in
        (* A run token of the same name, made anew, is another one. *)
        let run_token = Crypto.new_token Crypto.Run in
        let make name token =
          Lwt.map (stored "run token")
            (Store.create_run_token env.store ~name ~agent_id:agent.id
               ~vault_id:v.id ~token_hash:(Crypto.hash_token token)
               ~created_by:(Some u.id) ~expires_at:None)
        in
        let* (mine : Store.run_token) = make "mine" run_token in
        let* r =
          api_during env ~token:run_token `POST "/api/v1/sessions"
            (`Assoc where) (fun () ->
              let* () =
                done_ "revoke"
                  (Store.delete_run_token env.store mine.id
                     ~now:(Ptime_clock.now ()))
              in
              Lwt.map ignore (make "mine" (Crypto.new_token Crypto.Run)))
        in
        let _ = expect "a deleted run token" 401 r in
        let* sessions =
          Store.list_sessions env.store ~now:(Ptime_clock.now ()) ()
        in
        Alcotest.(check int)
          "no session" 0
          (List.length (stored "sessions" sessions));
        (* A session that ends proposes nothing. *)
        let* r =
          call_json env ~auth:(Token token) `POST "/api/v1/sessions"
            ~body:(`Assoc where) ()
        in
        let j = expect "session" 201 r in
        let+ r =
          api_during env
            ~token:(to_string (member "token" j))
            `POST "/api/v1/session/proposals"
            (`Assoc
               [ ("credentials", `List [ `Assoc [ ("key", `String "KEY") ] ]) ])
            (fun () ->
              done_ "revoke"
                (Store.revoke_session env.store
                   (to_string (member "id" j))
                   ~now:(Ptime_clock.now ())))
        in
        refused "a revoked session" (401, "the session is not valid") r);
    test "an agent is changed by those who manage it" (fun env ->
        let* u, token, _ = add_user env ~email:ann Member in
        let* v = vault env "main" in
        let* () = set_role env v u Role.Admin in
        let* agent =
          Lwt.map (stored "agent")
            (Store.create_agent env.store ~name:"bot" ~description:"")
        in
        let* () =
          done_ "grant"
            (Store.grant env.store ~agent_id:agent.id ~vault_id:v.id)
        in
        let go change =
          made_by env ann (fun () ->
              api_during env ~token `PATCH "/api/v1/agents/bot"
                (`Assoc [ ("description", `String "a bot") ])
                change)
        in
        let* r, made = go (leave env v u) in
        let _ = expect "not a member" 403 r in
        Alcotest.check actions "recorded" [] made;
        let* () = set_role env v u Role.Admin in
        let+ r, _ = go no_change in
        ignore (expect "an admin" 200 r));
    (* What a handler checks by itself: every [Store.requiring] of one has a
       case here. *)
    test "the API's sessions, run tokens and agents need the role at the save"
      (fun env ->
        let* u, token, _ = add_user env ~email:ann Member in
        let* (f : for_handlers) = for_handlers env u in
        let where = [ ("agent", `String "bot"); ("vault", `String "main") ] in
        Lwt_list.iter_s
          (fun (meth, target, body, refusals, saved) ->
            after_each env f u target refusals ~saved
              ~status:(fun (status, _) -> status)
              ~text:(fun (_, j) -> Yojson.Safe.to_string j)
              (fun () ->
                Lwt.return (call_json env ~auth:(Token token) meth target ?body)))
          [
            ( `DELETE,
              "/api/v1/sessions/" ^ f.session,
              None,
              [
                (left_main, 404, {|"session"|});
                (proxy_of_main, 403, "can revoke only what it made");
              ],
              204 );
            ( `DELETE,
              "/api/v1/run-tokens/" ^ f.run_token,
              None,
              [
                (left_main, 404, {|"run token"|});
                (proxy_of_main, 403, "can revoke only what it made");
              ],
              204 );
            ( `POST,
              "/api/v1/sessions",
              Some (`Assoc where),
              [ (left_main, 422, "no vault main") ],
              201 );
            ( `POST,
              "/api/v1/run-tokens",
              Some (`Assoc (("name", `String "ci") :: where)),
              [ (left_main, 422, "no vault main") ],
              201 );
            ( `PUT,
              "/api/v1/agents/bot/vaults/other",
              None,
              [
                (left_main, 403, "you do not manage this agent");
                (proxy_of_main, 403, "you do not manage this agent");
              ],
              204 );
            ( `PATCH,
              "/api/v1/agents/bot",
              Some (`Assoc [ ("description", `String "a bot") ]),
              [ (left_main, 403, "you do not manage this agent") ],
              200 );
            ( `DELETE,
              "/api/v1/agents/bot",
              None,
              [
                (left_main, 403, "you do not manage this agent");
                (proxy_of_main, 403, "you do not manage this agent");
              ],
              204 );
          ]);
    test "the UI's sessions, run tokens and agents need the role at the save"
      (fun env ->
        let* u, _, password = add_user env ~email:ann Member in
        let* o, _, owner_password =
          add_user env ~email:"olga@example.com" Owner
        in
        let* (f : for_handlers) = for_handlers env u in
        let* () = set_role env f.main o Role.Member in
        let* session, csrf = ui_session env ~email:ann ~password in
        let* owner_session, owner_csrf =
          ui_session env ~email:o.email ~password:owner_password
        in
        (* An owner manages every agent: only the role on the vault counts. *)
        let as_ann = (u, session, csrf, password)
        and as_owner = (o, owner_session, owner_csrf, owner_password) in
        Lwt_list.iter_s
          (fun ((u, session, csrf, password), confirmed, target, form, refusals)
             ->
            let post target form =
              ui env ~confirm:false ~session ~csrf `POST target ~form
            in
            after_each env f u target refusals ~saved:303
              ~status:(fun (p : page) ->
                (* A page that shows a new token is a save too. *)
                if p.status = 200 && reauth_key p.text = None then 303
                else p.status)
              ~text:(fun p -> p.text)
              (fun () ->
                if not confirmed then Lwt.return (post target form)
                else
                  let+ p = post target form () in
                  let key = Option.get (reauth_key p.text) in
                  post "/reauth" [ ("reauth", key); ("password", password) ]))
          [
            ( as_owner,
              false,
              "/agents/bot/sessions/" ^ f.session ^ "/revoke",
              [],
              [
                (left_main, 404, "session not found");
                (proxy_of_main, 403, "Your role on this vault");
              ] );
            ( as_owner,
              false,
              "/agents/bot/run-tokens/" ^ f.run_token ^ "/delete",
              [],
              [
                (left_main, 404, "run token not found");
                (proxy_of_main, 403, "Your role on this vault");
              ] );
            ( as_owner,
              true,
              "/agents/bot/sessions",
              [ ("vault", "main"); ("hours", "1") ],
              [ (left_main, 404, "vault main not found") ] );
            ( as_owner,
              true,
              "/agents/bot/run-tokens",
              [ ("vault", "main"); ("name", "ci") ],
              [ (left_main, 404, "vault main not found") ] );
            ( as_ann,
              true,
              "/vaults/other/agents",
              [ ("agent", "bot") ],
              [
                (left_main, 403, "You do not manage this agent");
                (proxy_of_main, 403, "You do not manage this agent");
              ] );
            ( as_ann,
              false,
              "/agents/bot/delete",
              [],
              [
                (left_main, 403, "You do not manage this agent");
                (proxy_of_main, 403, "You do not manage this agent");
              ] );
          ]);
    test "a handler of the API writes only with the need of its route"
      (fun env ->
        writes_with_its_need env (fun ~token ~session:_ write ->
            Api.with_auth env.api
              (And_handler (Instance Member, [ An_agent ]))
              (fun _ -> write ())
              (Dream.request ~method_:`POST ~target:"/"
                 ~headers:[ ("Authorization", "Bearer " ^ token) ]
                 "")));
    test "a handler of the UI writes only with the need of its route"
      (fun env ->
        writes_with_its_need env (fun ~token:_ ~session:(session, csrf) write ->
            Ui.behind_login env.api ~sensitive:false
              (And_handler (Instance Member, [ An_agent ]))
              (fun _ _ -> write ())
              (Dream.request ~method_:`POST ~target:"/"
                 ~headers:
                   [
                     ("Cookie", Ui.cookie_name ^ "=" ^ session);
                     ("X-CSRF-Token", csrf);
                   ]
                 "")));
    test "a password is replaced once, by whoever still knows it" (fun env ->
        let* u, token, password = add_user env ~email:ann Member in
        let put next () =
          call_json env ~auth:(Token token) `PUT "/api/v1/me/password"
            ~body:
              (`Assoc [ ("current", `String password); ("new", `String next) ])
            ()
        in
        let* r =
          while_waiting env "API password" (put "the first password") (fun () ->
              set_password env u "the other password")
        in
        let _ = expect "changed meanwhile" 403 r in
        let log_in password () =
          call_json env
            ~auth:(Basic (ann, password))
            `POST "/api/v1/tokens"
            ~body:(`Assoc [ ("name", `String "cli") ])
            ()
        in
        let* r = log_in "the other password" () in
        let _ = expect "the other password" 201 r in
        (* The token of a password that is no longer it. *)
        let* r, made =
          made_by env ann (fun () ->
              while_waiting env "API login" (log_in "the other password")
                (fun () -> set_password env u "the third password"))
        in
        let _ = expect "a token" 401 r in
        Alcotest.check actions "no token" [] made;
        let+ r =
          while_waiting env "API login" (log_in "the third password") no_change
        in
        ignore (expect "unchanged" 201 r));
    test "the UI's login needs the password until the end" (fun env ->
        let* u, _, password = add_user env ~email:ann Member in
        let log_in password () =
          ui env `POST "/login"
            ~form:[ ("email", ann); ("password", password) ]
            ()
        in
        let* p =
          while_waiting env "login" (log_in password) (fun () ->
              set_password env u "the other password")
        in
        Alcotest.(check int) "changed meanwhile" 401 p.status;
        Alcotest.(check bool) "no session" true (p.cookie = None);
        let+ p =
          while_waiting env "login" (log_in "the other password") no_change
        in
        Alcotest.(check int) "unchanged" 303 p.status);
    test "the UI's new password needs the current one until the end" (fun env ->
        let* u, _, password = add_user env ~email:ann Member in
        let* session, csrf = ui_session env ~email:ann ~password in
        let* p, made =
          made_by env ann (fun () ->
              while_waiting env "password"
                (fun () ->
                  ui env ~session ~csrf `POST "/account/password"
                    ~form:
                      [ ("current", password); ("new", "the first password") ]
                    ())
                (fun () ->
                  done_ "password"
                    (Store.change_password env.store ~user_id:u.id
                       ~keep_hash:(Some (Crypto.hash_token session))
                       (Crypto.hash_password ~params:fast "the other password"))))
        in
        check_contains "changed meanwhile" p.text "current password is wrong";
        Alcotest.check actions "recorded" [ "user.reauth_fail" ] made;
        let+ r =
          call_json env
            ~auth:(Basic (ann, "the other password"))
            `POST "/api/v1/tokens"
            ~body:(`Assoc [ ("name", `String "cli") ])
            ()
        in
        ignore (expect "the other password" 201 r));
    test "a confirmed action needs the role, the session and the password"
      (fun env ->
        let form =
          [
            ("email", "new@example.com");
            ("password", "a long password 1");
            ("instance_role", "owner");
          ]
        in
        let go change =
          let* u, _, password = add_user env ~email:ann Owner in
          let* session, csrf = ui_session env ~email:ann ~password in
          let* p =
            ui env ~confirm:false ~session ~csrf `POST "/users" ~form ()
          in
          let key = Option.get (reauth_key p.text) in
          let* p, made =
            made_by env ann (fun () ->
                while_waiting env "confirming"
                  (fun () ->
                    ui env ~confirm:false ~session ~csrf `POST "/reauth"
                      ~form:[ ("reauth", key); ("password", password) ]
                      ())
                  (fun () -> change u session))
          in
          let* l = users env in
          let+ found = Store.get_user env.store u.id in
          let role =
            Result.map (fun (u : Store.user) -> u.instance_role) found
          in
          (p, made, List.mem "new@example.com" l, u, role)
        in
        let forget (u : Store.user) =
          Lwt.map ignore (Store.delete_user env.store u.id)
        in
        let* p, made, exists, u, _ =
          go (fun u _ ->
              done_ "role" (Store.set_instance_role env.store u.id Member))
        in
        Alcotest.(check int) "another role" 403 p.status;
        Alcotest.check actions "recorded" [] made;
        Alcotest.(check bool) "no user" false exists;
        Alcotest.(check bool)
          "no list of the users" false
          (contains p.text "owner@example.com");
        let* () = forget u in
        let* p, made, exists, u, _ =
          go (fun _ session ->
              done_ "log out"
                (Store.delete_ui_session env.store
                   ~token_hash:(Crypto.hash_token session)))
        in
        Alcotest.(check (option string)) "no session" (Some "/login") p.location;
        Alcotest.check actions "recorded" [] made;
        Alcotest.(check bool) "no user" false exists;
        let* () = forget u in
        let* p, made, exists, u, _ =
          go (fun u session ->
              done_ "password"
                (Store.change_password env.store ~user_id:u.id
                   ~keep_hash:(Some (Crypto.hash_token session))
                   (Crypto.hash_password ~params:fast "the other password")))
        in
        Alcotest.(check int) "another password" 401 p.status;
        Alcotest.check actions "recorded" [ "user.reauth_fail" ] made;
        Alcotest.(check bool) "no user" false exists;
        let* () = forget u in
        let+ p, made, exists, _, _ = go (fun _ _ -> Lwt.return_unit) in
        Alcotest.(check int) "unchanged" 303 p.status;
        Alcotest.check actions "recorded" [ "user.create" ] made;
        Alcotest.(check bool) "the user" true exists);
    test "the UI's changes need the role on the vault" (fun env ->
        let* u, _, password = add_user env ~email:ann Member in
        let* v = vault env "main" in
        let* session, csrf = ui_session env ~email:ann ~password in
        let calls =
          [
            ( "/vaults/main/credentials",
              [ ("key", "TOKEN"); ("value", "a value") ],
              Role.Member );
            ( "/vaults/main/settings",
              [ ("name", "main"); ("policy", "passthrough") ],
              Role.Admin );
          ]
        in
        let* () =
          Lwt_list.iter_s
            (fun (target, form, role) ->
              let go change =
                let* () = set_role env v u role in
                made_by env ann (fun () ->
                    form_during env ~session ~csrf target form change)
              in
              let* (status, _, text), made = go (leave env v u) in
              Alcotest.(check int) (target ^ ", not a member") 404 status;
              check_contains target text "vault main not found";
              Alcotest.check actions (target ^ ": recorded") [] made;
              let* (status, _, _), made =
                go (fun () -> set_role env v u Role.Proxy)
              in
              Alcotest.(check int) (target ^ ", a proxy") 403 status;
              Alcotest.check actions (target ^ ": recorded") [] made;
              let+ (status, _, _), made = go no_change in
              Alcotest.(check bool) (target ^ ": saved") true (status < 400);
              Alcotest.(check int)
                (target ^ ": recorded once")
                1 (List.length made))
            calls
        in
        (* Making a service is confirmed with the password. *)
        let go change =
          let* () = set_role env v u Role.Member in
          let* p =
            ui env ~confirm:false ~session ~csrf `POST "/vaults/main/services"
              ~form:
                [
                  ("name", "example");
                  ("host", "api.example.com");
                  ("auth_type", "bearer");
                  ("bearer_token", "TOKEN");
                ]
              ()
          in
          let key = Option.get (reauth_key p.text) in
          made_by env ann (fun () ->
              while_waiting env "confirming"
                (fun () ->
                  ui env ~confirm:false ~session ~csrf `POST "/reauth"
                    ~form:[ ("reauth", key); ("password", password) ]
                    ())
                change)
        in
        let* p, made = go (leave env v u) in
        Alcotest.(check int) "a service, not a member" 404 p.status;
        Alcotest.check actions "recorded" [] made;
        let* p, made = go (fun () -> set_role env v u Role.Proxy) in
        Alcotest.(check int) "a service, a proxy" 403 p.status;
        Alcotest.check actions "recorded" [] made;
        let+ p, made = go no_change in
        Alcotest.(check int) "a service" 303 p.status;
        Alcotest.check actions "recorded" [ "service.create" ] made);
    test "connecting an OAuth credential ends with the access" (fun env ->
        let* u, _, password = add_user env ~email:ann Member in
        let* v = vault env "main" in
        let go ~before ~during =
          let* () = set_role env v u Role.Member in
          let* session, csrf = ui_session env ~email:ann ~password in
          let* p =
            ui env ~session ~csrf `POST "/vaults/main/credentials/connect"
              ~form:
                [
                  ("key", "DRIVE_TOKEN");
                  ("authorize_url", "https://idp.example/authorize");
                  ("token_url", env.endpoint.url);
                  ("client_id", "client-1");
                  ("token_auth", "none");
                ]
              ()
          in
          Alcotest.(check int) "to the provider" 303 p.status;
          let u = Uri.of_string (Option.get p.location) in
          let q k = Option.get (Uri.get_query_param u k) in
          let cookie = Option.get (set_cookie Ui.connect_cookie p) in
          let* () = before session in
          env.endpoint.code <- Some ("code-1", q "code_challenge");
          env.endpoint.before <- (fun () -> during session);
          Lwt.finalize
            (fun () ->
              made_by env ann (fun () ->
                  ui env
                    ~extra:[ ("Cookie", cookie_value cookie) ]
                    `GET
                    ("/oauth/callback?"
                    ^ Uri.encoded_of_query
                        [ ("code", [ "code-1" ]); ("state", [ q "state" ]) ])
                    ()))
            (fun () ->
              env.endpoint.before <- Lwt.return;
              Lwt.return_unit)
        in
        let nothing _ = Lwt.return_unit in
        let log_out session =
          done_ "log out"
            (Store.delete_ui_session env.store
               ~token_hash:(Crypto.hash_token session))
        in
        let* () =
          Lwt_list.iter_s
            (fun (what, before, during) ->
              let* p, made = go ~before ~during in
              Alcotest.(check int) what 403 p.status;
              Alcotest.check actions (what ^ ": recorded") [] made;
              let+ l = Store.list_credentials env.store ~vault_id:v.id in
              Alcotest.(check int)
                (what ^ ": nothing stored")
                0
                (List.length (stored "credentials" l)))
            [
              ("logged out before", log_out, nothing);
              ("logged out during", nothing, log_out);
              ("left during", nothing, fun _ -> leave env v u ());
            ]
        in
        let+ p, _ = go ~before:nothing ~during:nothing in
        Alcotest.(check int) "unchanged" 200 p.status);
    test "approving with an OAuth slot ends with its session" (fun env ->
        let* token = proposal_setup env in
        let* id = propose_oauth env token in
        let go change =
          let* session, csrf = log_in env in
          let* a =
            approve_oauth env ~session ~csrf id ~form:the_form ~finish:false
          in
          let text = (Option.get a.callback).text in
          let prefix = {|name="approval" value="|} in
          let i = find_from text 0 prefix + String.length prefix in
          let key = String.sub text i (String.index_from text i '"' - i) in
          env.endpoint.before <- (fun () -> change session);
          Lwt.finalize
            (fun () ->
              ui env ~session ~csrf `POST
                ("/vaults/main/proposals/" ^ id ^ "/connected")
                ~form:[ ("approval", key) ]
                ())
            (fun () ->
              env.endpoint.before <- Lwt.return;
              Lwt.return_unit)
        in
        let* p =
          go (fun session ->
              done_ "log out"
                (Store.delete_ui_session env.store
                   ~token_hash:(Crypto.hash_token session)))
        in
        Alcotest.(check (option string)) "logged out" (Some "/login") p.location;
        let* () = nothing_saved "logged out" env id in
        let+ p = go (fun _ -> Lwt.return_unit) in
        Alcotest.(check (pair int (option string)))
          "unchanged"
          (303, Some ("/vaults/main/proposals/" ^ id ^ "?done=approved"))
          (p.status, p.location));
    test "linking from the account page ends with its session" (fun env ->
        with_idp env (fun idp api ->
            let* u, _, password = add_user env ~email:ann Member in
            let go change =
              let* session, csrf = ui_session env ~email:ann ~password in
              let* p =
                ui
                  ~api_of:(fun _ -> api)
                  env ~session ~csrf `POST "/account/identities" ~form:[] ()
              in
              let* () = change session in
              callback env api idp ~subject:"ann-at-idp" p
            in
            let identities () =
              let+ l = Store.list_identities ~user_id:u.id env.store in
              List.length (stored "identities" l)
            in
            let* p =
              go (fun session ->
                  done_ "log out"
                    (Store.delete_ui_session env.store
                       ~token_hash:(Crypto.hash_token session)))
            in
            Alcotest.(check int) "logged out" 403 p.status;
            let* n = identities () in
            Alcotest.(check int) "not linked" 0 n;
            let* p = go (fun _ -> Lwt.return_unit) in
            Alcotest.(check int) "unchanged" 200 p.status;
            let+ n = identities () in
            Alcotest.(check int) "linked" 1 n));
    test "the master password is replaced once" (fun env ->
        let put next =
          call_json env `PUT "/api/v1/master-password"
            ~body:
              (`Assoc [ ("current", `String master); ("new", `String next) ])
            ()
        in
        (* Another server replaced the key first. *)
        let* answer =
          Test_db.while_locked env.store
            (fun (module C : Caqti_lwt.CONNECTION) ->
              C.exec
                Caqti_request.Infix.(
                  (Caqti_type.octets ->. Caqti_type.unit)
                    "UPDATE master_key SET salt = ?")
                "another")
            (fun () -> put "the first new one")
        in
        let _ = expect "another key" 403 answer in
        let* () =
          check_record "recorded" env
            ("user.reauth_fail", "wrong_master_password")
        in
        let+ k = Store.get_master_key env.store in
        Alcotest.(check string)
          "the other key is kept" "another" (Option.get (stored "key" k)).salt);
  ]

let () =
  Lwt_main.run
    (Alcotest_lwt.run "keystile.web"
       [
         ("api", tests);
         ("ui", ui_tests);
         ("oidc", oidc_tests);
         ("oidc create users", oidc_create_tests);
         ("links", link_tests);
         ("i18n", i18n_tests);
         ("concurrency", concurrency_tests);
         ("trusted proxy", trusted_proxy_tests);
         ("openapi", [ openapi; every_body_is_tested ]);
         ("unknown fields", unknown_field_tests);
         ("roles", role_tests);
         ("audit", audit_tests);
         ("login records", login_record_tests);
         ("OAuth", oauth_tests);
         ("catalog", catalog_tests);
         ("proposals", proposal_tests);
         ("approving proposals", approval_tests);
         ("OAuth slots", oauth_proposal_tests);
         ("confirming", reauth_tests);
         ("master password", master_password_tests);
         ("agent tokens", agent_token_tests);
         ("token expiries", token_expiry_tests);
         ("scrypt", slot_tests);
         ("passwords and link URLs", password_link_url_tests);
         ("unlinking and link URLs", unlink_link_url_tests);
         ("users' pages", user_page_tests);
         ("link URLs in the API", link_url_api_tests);
         ("revoking link URLs", revoke_link_url_tests);
         ("API tokens and link URLs", token_link_url_tests);
         ("access when saving", access_tests);
       ])
