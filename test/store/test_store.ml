open Keystile_core
open Keystile_store
open Lwt.Syntax

let ok what p =
  let+ r = p in
  match r with
  | Ok x -> x
  | Error e -> Alcotest.failf "%s: %s" what (Store.error_message e)

let expect_error what pred p =
  let+ r = p in
  match r with
  | Ok _ -> Alcotest.failf "%s: expected an error" what
  | Error e ->
      if not (pred e) then
        Alcotest.failf "%s: unexpected error %s" what (Store.error_message e)

let is_conflict = function Store.Conflict _ -> true | _ -> false
let is_invalid = function Store.Invalid _ -> true | _ -> false
let is_not_found = function Store.Not_found _ -> true | _ -> false
let is_forbidden = function Store.Forbidden _ -> true | _ -> false

(* A store on a SQLite file, for the tests about the file itself. *)
let with_file f =
  let path = Filename.temp_file "keystile-test" ".db" in
  Sys.remove path;
  let* db = ok "open" (Store.open_file path) in
  Lwt.finalize
    (fun () -> f db path)
    (fun () ->
      let+ () = Store.close db in
      List.iter
        (fun p -> if Sys.file_exists p then Sys.remove p)
        [ path; path ^ "-wal"; path ^ "-shm" ])

let test name f =
  Alcotest_lwt.test_case name `Quick (fun _ () -> Test_db.with_store f)

let test_file name f =
  Alcotest_lwt.test_case name `Quick (fun _ () -> with_file f)

let span s = Option.get (Ptime.Span.of_float_s s)
let at s = Option.get (Ptime.add_span (Ptime_clock.now ()) (span s))

let service ?(host = "api.example.com") ?path_prefix ?(enabled = true) name auth
    =
  match Service.make ~name ~host ?path_prefix ~auth ~enabled () with
  | Ok s -> s
  | Error e -> Alcotest.fail e

let opening =
  [
    test_file "schema and file mode" (fun db path ->
        let+ v = ok "version" (Store.schema_version db) in
        Alcotest.(check int) "version" 14 v;
        Alcotest.(check int) "mode" 0o600 ((Unix.stat path).st_perm land 0o777));
    test_file "read-only: no migrations, no writes" (fun _ path ->
        (* An empty file stays empty: open_file would create the tables. *)
        let empty = Filename.temp_file "keystile-test" ".db" in
        let* ro = ok "open empty" (Store.open_read_only empty) in
        let* v = Store.schema_version ro in
        let* () = Store.close ro in
        Alcotest.(check bool) "no schema" true (Result.is_error v);
        Alcotest.(check int) "still empty" 0 (Unix.stat empty).st_size;
        Sys.remove empty;
        let* ro = ok "open" (Store.open_read_only path) in
        let* v = ok "version" (Store.schema_version ro) in
        Alcotest.(check int) "version" Store.latest_schema_version v;
        let* w = Store.create_vault ro ~name:"main" ~policy:Deny in
        let+ () = Store.close ro in
        Alcotest.(check bool) "writes fail" true (Result.is_error w));
    Alcotest_lwt.test_case "reopen keeps data" `Quick (fun _ () ->
        let path = Filename.temp_file "keystile-test" ".db" in
        Sys.remove path;
        let* db = ok "open" (Store.open_file path) in
        let* _ = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = Store.close db in
        let* db = ok "reopen" (Store.open_file path) in
        let* vs = ok "list" (Store.list_vaults db) in
        let+ () = Store.close db in
        Alcotest.(check (list string))
          "vaults" [ "main" ]
          (List.map (fun (v : Store.vault) -> v.name) vs));
    Alcotest_lwt.test_case "substitutions move to named places" `Quick
      (fun _ () ->
        (* A database at schema version 1, with services as they were saved
           then: substitutions in any header, the path or the query. *)
        let path = Filename.temp_file "keystile-test" ".db" in
        Sys.remove path;
        let uri =
          Uri.make ~scheme:"sqlite3" ~path ~query:[ ("create", [ "true" ]) ] ()
        in
        let* c = Caqti_lwt_unix.connect uri in
        let (module C : Caqti_lwt.CONNECTION) =
          match c with
          | Ok c -> c
          | Error e -> Alcotest.fail (Caqti_error.show e)
        in
        let exec s =
          let+ r =
            C.exec
              (Caqti_request.Infix.(Caqti_type.(unit ->. unit)) ~oneshot:true s)
              ()
          in
          match r with
          | Ok () -> ()
          | Error e -> Alcotest.fail (Caqti_error.show e)
        in
        let* () =
          Lwt_list.iter_s exec
            (List.hd Schema.sqlite
            @ [
                "CREATE TABLE schema_version (version INTEGER NOT NULL)";
                "INSERT INTO schema_version VALUES (1)";
                "INSERT INTO vaults VALUES ('v', 'main', 'deny', \
                 '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')";
              ])
        in
        let service id subs =
          exec
            (Printf.sprintf
               "INSERT INTO services VALUES ('%s', 'v', '%s', \
                '%s.example.com', NULL, NULL, '{\"type\":\"none\"}', '%s', 1, \
                '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')"
               id id id subs)
        in
        let* () =
          service "header"
            {|[{"key":"K","placeholder":"__k__","in":["header","path"]}]|}
        in
        let* () =
          service "path" {|[{"key":"K","placeholder":"__k__","in":["path"]}]|}
        in
        let* () =
          service "query"
            {|[{"key":"K","placeholder":"__k__","in":["path","query","body"]},{"key":"L","placeholder":"__l__","in":["body"]}]|}
        in
        let* () = service "none" "[]" in
        let* () = C.disconnect () in
        let* db = ok "open" (Store.open_file path) in
        let* v = ok "vault" (Store.get_vault db "main") in
        let* services = ok "services" (Store.list_services db ~vault_id:v.id) in
        let+ () = Store.close db in
        List.iter
          (fun p -> if Sys.file_exists p then Sys.remove p)
          [ path; path ^ "-wal"; path ^ "-shm" ];
        let places name =
          let s =
            List.find
              (fun (s : Store.service) -> s.service.name = name)
              services
          in
          ( List.map
              (fun (x : Substitution.t) ->
                List.map Substitution.string_of_surface x.surfaces)
              s.service.substitutions,
            s.service.substitution_headers,
            s.service.substitution_query_params )
        in
        let check name expected =
          Alcotest.(
            check (triple (list (list string)) (list string) (list string)))
            name expected (places name)
        in
        check "header" ([ [ "header" ] ], [ "Authorization" ], []);
        check "path" ([ [ "header" ] ], [], []);
        check "query" ([ [ "query"; "body" ]; [ "body" ] ], [], []);
        check "none" ([], [], []));
    Alcotest_lwt.test_case "run tokens and sessions without access go" `Quick
      (fun _ () ->
        (* A database at schema version 3, where removing an access left the
           pair's run tokens and sessions. *)
        let path = Filename.temp_file "keystile-test" ".db" in
        Sys.remove path;
        let uri =
          Uri.make ~scheme:"sqlite3" ~path ~query:[ ("create", [ "true" ]) ] ()
        in
        let connect () =
          let+ c = Caqti_lwt_unix.connect uri in
          match c with
          | Ok c -> c
          | Error e -> Alcotest.fail (Caqti_error.show e)
        in
        let* (module C : Caqti_lwt.CONNECTION) = connect () in
        let exec s =
          let+ r =
            C.exec
              (Caqti_request.Infix.(Caqti_type.(unit ->. unit)) ~oneshot:true s)
              ()
          in
          match r with
          | Ok () -> ()
          | Error e -> Alcotest.fail (Caqti_error.show e)
        in
        let t0 = "'2026-01-01T00:00:00.000000Z'" in
        let later = "'2099-01-01T00:00:00.000000Z'" in
        let* () =
          Lwt_list.iter_s exec
            (List.concat (List.filteri (fun i _ -> i < 3) Schema.sqlite)
            @ [
                "CREATE TABLE schema_version (version INTEGER NOT NULL)";
                "INSERT INTO schema_version VALUES (3)";
                Printf.sprintf
                  "INSERT INTO vaults VALUES ('v1', 'main', 'deny', %s, %s), \
                   ('v2', 'other', 'deny', %s, %s)"
                  t0 t0 t0 t0;
                Printf.sprintf
                  "INSERT INTO agents (id, name, created_at, updated_at) \
                   VALUES ('a', 'bot', %s, %s)"
                  t0 t0;
                (* bot has access to other only. *)
                Printf.sprintf "INSERT INTO agent_vaults VALUES ('a', 'v2', %s)"
                  t0;
                Printf.sprintf
                  "INSERT INTO run_tokens (id, name, agent_id, vault_id, \
                   token_hash, created_at) VALUES ('r1', 'old', 'a', 'v1', \
                   'h1', %s), ('r2', 'kept', 'a', 'v2', 'h2', %s)"
                  t0 t0;
                Printf.sprintf
                  "INSERT INTO sessions (id, agent_id, vault_id, token_hash, \
                   created_at, expires_at, run_token_id) VALUES ('s1', 'a', \
                   'v1', 's1', %s, %s, 'r1'), ('s2', 'a', 'v2', 's2', %s, %s, \
                   'r2')"
                  t0 later t0 later;
              ])
        in
        let* () = C.disconnect () in
        let* db = ok "open" (Store.open_file path) in
        let now = Ptime_clock.now () in
        let* runs = ok "run tokens" (Store.list_run_tokens db ()) in
        let* sessions = ok "sessions" (Store.list_sessions db ~now ()) in
        let* () = Store.close db in
        let* (module C : Caqti_lwt.CONNECTION) = connect () in
        let* revoked =
          C.find
            (Caqti_request.Infix.(Caqti_type.(unit ->! option string))
               ~oneshot:true "SELECT revoked_at FROM sessions WHERE id = 's1'")
            ()
        in
        let+ () = C.disconnect () in
        List.iter
          (fun p -> if Sys.file_exists p then Sys.remove p)
          [ path; path ^ "-wal"; path ^ "-shm" ];
        Alcotest.(check (list string))
          "run tokens" [ "r2" ]
          (List.map (fun (r : Store.run_token) -> r.id) runs);
        Alcotest.(check (list string))
          "active sessions" [ "s2" ]
          (List.map (fun (s : Store.session) -> s.id) sessions);
        match revoked with
        | Ok (Some t) -> (
            Alcotest.(check int) "time's width" 27 (String.length t);
            match Ptime.of_rfc3339 t with
            | Ok (t, _, _) ->
                if Ptime.is_later t ~than:now then
                  Alcotest.fail "revoked in the future"
            | Error _ -> Alcotest.failf "not a time: %s" t)
        | Ok None -> Alcotest.fail "s1 is not revoked"
        | Error e -> Alcotest.fail (Caqti_error.show e));
  ]

let vaults =
  [
    test "create, rename, policy, delete" (fun db ->
        let* v =
          ok "create" (Store.create_vault db ~name:"main" ~policy:Deny)
        in
        let* () =
          expect_error "duplicate" is_conflict
            (Store.create_vault db ~name:"main" ~policy:Deny)
        in
        let* () =
          expect_error "bad name" is_invalid
            (Store.create_vault db ~name:"Main" ~policy:Deny)
        in
        let* v' =
          ok "update"
            (Store.update_vault db ~vault_id:v.id ~name:"prod"
               ~policy:Passthrough ())
        in
        Alcotest.(check string) "id kept" v.id v'.id;
        let* got = ok "get" (Store.get_vault db "prod") in
        Alcotest.(check bool) "policy" true (got.policy = Passthrough);
        let* () = ok "delete" (Store.delete_vault db ~vault_id:v.id) in
        expect_error "gone" is_not_found (Store.get_vault db "prod"));
  ]

let credentials_and_services =
  [
    test "credentials are sealed and services need them" (fun db ->
        let key, _ = Keystile_crypto.Crypto.generate_key () in
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let context = Store.credential_context ~vault_id:v.id ~key:"TOKEN" in
        let sealed = Keystile_crypto.Crypto.seal key ~context "s3cret" in
        let svc = service "api" (Bearer { token = "TOKEN" }) in
        let* () =
          expect_error "missing credential" is_invalid
            (Store.create_service db ~vault_id:v.id svc)
        in
        let* () =
          ok "set"
            (Store.set_credential db ~vault_id:v.id ~key:"TOKEN"
               ~ciphertext:sealed)
        in
        let* stored =
          ok "get"
            (Store.get_credential_ciphertext db ~vault_id:v.id ~key:"TOKEN")
        in
        Alcotest.(check (result string string))
          "opens" (Ok "s3cret")
          (Keystile_crypto.Crypto.open_ key ~context (Option.get stored));
        let* _ = ok "service" (Store.create_service db ~vault_id:v.id svc) in
        let* () =
          expect_error "same rule" is_conflict
            (Store.create_service db ~vault_id:v.id
               (service "other" (Bearer { token = "TOKEN" })))
        in
        let* () =
          expect_error "in use" is_conflict
            (Store.delete_credential db ~vault_id:v.id ~key:"TOKEN")
        in
        let* replaced =
          ok "replace"
            (Store.replace_service db ~vault_id:v.id "api"
               (service ~path_prefix:"/v1/" "api-v1" No_auth))
        in
        Alcotest.(check string) "renamed" "api-v1" replaced.service.name;
        let* () =
          ok "now unused"
            (Store.delete_credential db ~vault_id:v.id ~key:"TOKEN")
        in
        let* services = ok "list" (Store.list_services db ~vault_id:v.id) in
        Alcotest.(check (list string))
          "services" [ "api-v1" ]
          (List.map (fun (s : Store.service) -> s.service.name) services);
        (* A vault whose services use credentials can be deleted, also on
           PostgreSQL. *)
        let* () =
          ok "set again"
            (Store.set_credential db ~vault_id:v.id ~key:"TOKEN"
               ~ciphertext:sealed)
        in
        let* _ =
          ok "in use again" (Store.create_service db ~vault_id:v.id svc)
        in
        ok "delete the vault" (Store.delete_vault db ~vault_id:v.id));
    test "services keep their auth and substitutions" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () =
          ok "a"
            (Store.set_credential db ~vault_id:v.id ~key:"A" ~ciphertext:"x")
        in
        let* () =
          ok "b"
            (Store.set_credential db ~vault_id:v.id ~key:"B" ~ciphertext:"x")
        in
        let sub =
          Result.get_ok
            (Substitution.make ~key:"B" ~placeholder:"__b__" ~surfaces:[ Body ]
               ())
        in
        let svc =
          Result.get_ok
            (Service.make ~name:"svc" ~host:"*.example.com" ~port:8443
               ~path_prefix:"/api/"
               ~auth:(Api_key { key = "A"; header = "X-Key"; prefix = "k " })
               ~substitutions:[ sub ] ~enabled:false ())
        in
        let* _ = ok "create" (Store.create_service db ~vault_id:v.id svc) in
        let+ got = ok "get" (Store.get_service db ~vault_id:v.id "svc") in
        Alcotest.(check string)
          "same"
          (Yojson.Safe.to_string (Json.service_to_json svc))
          (Yojson.Safe.to_string (Json.service_to_json got.service)));
  ]

(* A vault and a member of it, who makes its sessions and run tokens. *)
let maker_vault db =
  let* u =
    ok "maker"
      (Store.create_user db ~email:"maker@example.com" ~password_hash:"h"
         ~instance_role:Member)
  in
  let+ v =
    ok "vault"
      (Store.create_vault db ~created_by:u.id ~name:"main" ~policy:Deny)
  in
  (v, u.id)

(* OAuth credentials: refreshing under a lease, at a generation. *)
let oauth_client : Store.oauth_client =
  {
    token_url = "https://auth.example.com/token";
    client_id = "client-1";
    token_auth = `Basic;
    scopes = Some "read write";
  }

let set_oauth ?(refresh_token = "refresh-0") db ~vault_id key =
  ok "set oauth"
    (Store.set_oauth_credential db ~vault_id ~key ~ciphertext:"access-0"
       ~client:oauth_client
       ~secrets:{ client_secret = Some "secret"; refresh_token }
       ~expires_at:(Some (at 3600.)))

let refresh_state db ~vault_id key =
  let+ r = ok "get" (Store.get_oauth_refresh db ~vault_id ~key) in
  match r with Some r -> r | None -> Alcotest.fail "not an OAuth credential"

let lease db (r : Store.oauth_refresh) ~now =
  ok "lease"
    (Store.take_refresh_lease db ~credential_id:r.credential_id
       ~generation:r.generation ~now
       ~until:(Option.get (Ptime.add_span now (span 60.))))

let finish ?refresh_token db (r : Store.oauth_refresh) ciphertext =
  ok "finish"
    (Store.finish_refresh db ~credential_id:r.credential_id
       ~generation:r.generation ~ciphertext ~refresh_token
       ~expires_at:(Some (at 7200.))
       ~now:(at 0.))

let ciphertext db ~vault_id key =
  let+ c = ok "value" (Store.get_credential_ciphertext db ~vault_id ~key) in
  Option.get c

let oauth_credentials =
  [
    test "an OAuth credential lists its client and state" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () =
          ok "static"
            (Store.set_credential db ~vault_id:v.id ~key:"A" ~ciphertext:"x")
        in
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* l = ok "list" (Store.list_credentials db ~vault_id:v.id) in
        (match l with
        | [ a; b ] ->
            Alcotest.(check bool) "A is static" true (a.oauth = None);
            let o = Option.get b.oauth in
            Alcotest.(check bool) "client" true (o.client = oauth_client);
            Alcotest.(check bool) "expires" true (o.expires_at <> None);
            Alcotest.(check bool) "refreshed" true (o.last_refreshed_at <> None);
            Alcotest.(check bool) "not stopped" false o.stopped
        | _ -> Alcotest.fail "two credentials");
        let* r = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check string)
          "refresh token" "refresh-0" r.secrets.refresh_token;
        Alcotest.(check (option string))
          "secret" (Some "secret") r.secrets.client_secret;
        let* c = ciphertext db ~vault_id:v.id "B" in
        Alcotest.(check string) "access token is the value" "access-0" c;
        let* none =
          ok "static" (Store.get_oauth_refresh db ~vault_id:v.id ~key:"A")
        in
        Alcotest.(check bool) "static has none" true (none = None);
        (* Set as static, it is static again. *)
        let* () =
          ok "static again"
            (Store.set_credential db ~vault_id:v.id ~key:"B" ~ciphertext:"y")
        in
        let* l = ok "list" (Store.list_credentials db ~vault_id:v.id) in
        Alcotest.(check bool)
          "no OAuth left" true
          (List.for_all (fun (c : Store.credential) -> c.oauth = None) l);
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* () =
          ok "delete" (Store.delete_credential db ~vault_id:v.id ~key:"B")
        in
        let+ none =
          ok "gone" (Store.get_oauth_refresh db ~vault_id:v.id ~key:"B")
        in
        Alcotest.(check bool) "deleted with it" true (none = None));
    test "a refresh under a lease, once per generation" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* before = ok "list" (Store.list_credentials db ~vault_id:v.id) in
        let* r = refresh_state db ~vault_id:v.id "B" in
        let* got = lease db r ~now:(at 0.) in
        Alcotest.(check bool) "leased" true got;
        let* again = lease db r ~now:(at 1.) in
        Alcotest.(check bool) "not while it runs" false again;
        let* written = finish db r "access-1" in
        Alcotest.(check bool) "written" true written;
        let* late = finish ~refresh_token:"late" db r "access-late" in
        Alcotest.(check bool) "a late write changes nothing" false late;
        let* c = ciphertext db ~vault_id:v.id "B" in
        Alcotest.(check string) "new access token" "access-1" c;
        let* r' = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check int) "next generation" (r.generation + 1) r'.generation;
        Alcotest.(check string)
          "refresh token kept" "refresh-0" r'.secrets.refresh_token;
        Alcotest.(check bool) "lease ended" true (r'.lease_until = None);
        let* got = lease db r' ~now:(at 2.) in
        let* _ = finish ~refresh_token:"refresh-2" db r' "access-2" in
        Alcotest.(check bool) "leased again" true got;
        let* r'' = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check string) "rotated" "refresh-2" r''.secrets.refresh_token;
        let+ after = ok "list" (Store.list_credentials db ~vault_id:v.id) in
        Alcotest.(check bool)
          "updated_at stays" true
          ((List.hd before).updated_at = (List.hd after).updated_at));
    test "a lease that ran out can be taken" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* r = refresh_state db ~vault_id:v.id "B" in
        let* _ = lease db r ~now:(at 0.) in
        let+ got = lease db r ~now:(at 61.) in
        Alcotest.(check bool) "taken" true got);
    test "pasting again during a refresh wins" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* r = refresh_state db ~vault_id:v.id "B" in
        let* _ = lease db r ~now:(at 0.) in
        let* () = set_oauth ~refresh_token:"pasted" db ~vault_id:v.id "B" in
        let* written = finish ~refresh_token:"old" db r "access-old" in
        Alcotest.(check bool) "not written" false written;
        let* r' = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check string) "pasted stays" "pasted" r'.secrets.refresh_token;
        Alcotest.(check bool) "no lease" true (r'.lease_until = None);
        let+ c = ciphertext db ~vault_id:v.id "B" in
        Alcotest.(check string) "pasted value" "access-0" c);
    (* Static between two OAuth settings: the generation goes on, so that a
       refresh of the first one cannot write over the second. *)
    test "static, then OAuth again: a late refresh changes nothing" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* r = refresh_state db ~vault_id:v.id "B" in
        let* _ = lease db r ~now:(at 0.) in
        let again () =
          let* () =
            ok "static"
              (Store.set_credential db ~vault_id:v.id ~key:"B" ~ciphertext:"s")
          in
          set_oauth ~refresh_token:"pasted" db ~vault_id:v.id "B"
        in
        let* () = again () in
        let* written = finish ~refresh_token:"old" db r "access-old" in
        Alcotest.(check bool) "finish: not written" false written;
        let* r' = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check string) "pasted stays" "pasted" r'.secrets.refresh_token;
        Alcotest.(check bool)
          "later generation" true
          (r'.generation > r.generation);
        let* _ = lease db r' ~now:(at 0.) in
        let* () = again () in
        let* failed =
          ok "fail"
            (Store.fail_refresh db ~credential_id:r'.credential_id
               ~generation:r'.generation ~error:"HTTP 400 invalid_grant"
               ~stop:true ~retry_at:None ~now:(at 0.))
        in
        Alcotest.(check bool) "fail: not written" false failed;
        let+ r'' = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check bool) "not stopped" false r''.stopped);
    test "failures: a pause, or a stop until set again" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "B" in
        let* r = refresh_state db ~vault_id:v.id "B" in
        let* _ = lease db r ~now:(at 0.) in
        let* failed =
          ok "fail"
            (Store.fail_refresh db ~credential_id:r.credential_id
               ~generation:r.generation ~error:"HTTP 503 other" ~stop:false
               ~retry_at:(Some (at 30.))
               ~now:(at 0.))
        in
        Alcotest.(check bool) "recorded" true failed;
        let* r = refresh_state db ~vault_id:v.id "B" in
        let* got = lease db r ~now:(at 10.) in
        Alcotest.(check bool) "paused" false got;
        let* got = lease db r ~now:(at 31.) in
        Alcotest.(check bool) "tried later" true got;
        let* _ =
          ok "fail"
            (Store.fail_refresh db ~credential_id:r.credential_id
               ~generation:r.generation ~error:"HTTP 400 invalid_grant"
               ~stop:true ~retry_at:None ~now:(at 31.))
        in
        let* r = refresh_state db ~vault_id:v.id "B" in
        Alcotest.(check bool) "stopped" true r.stopped;
        let* got = lease db r ~now:(at 100.) in
        Alcotest.(check bool) "not tried again" false got;
        let* l = ok "list" (Store.list_credentials db ~vault_id:v.id) in
        let o = Option.get (List.hd l).oauth in
        Alcotest.(check (option string))
          "error" (Some "HTTP 400 invalid_grant") o.last_error;
        let* () = set_oauth db ~vault_id:v.id "B" in
        let+ l = ok "list" (Store.list_credentials db ~vault_id:v.id) in
        let o = Option.get (List.hd l).oauth in
        Alcotest.(check bool) "set again: going" false o.stopped;
        Alcotest.(check (option string)) "no error" None o.last_error);
    (* Two servers (two stores on PostgreSQL) try at once, at the same
       generation: one gets the lease, and one write lands. *)
    test "two servers refresh once" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "B" in
        Test_db.with_second_store db @@ fun other ->
        let* r = refresh_state db ~vault_id:v.id "B" in
        let now = at 0. in
        let* leases =
          Lwt_list.map_p
            (fun s -> lease s r ~now)
            (List.concat (List.init 10 (fun _ -> [ db; other ])))
        in
        Alcotest.(check int)
          "one lease" 1
          (List.length (List.filter Fun.id leases));
        let* writes =
          Lwt_list.map_p
            (fun (s, i) -> finish s r (Printf.sprintf "access-%d" i))
            (List.concat (List.init 10 (fun i -> [ (db, i); (other, i + 10) ])))
        in
        Alcotest.(check int)
          "one write" 1
          (List.length (List.filter Fun.id writes));
        let+ r' = refresh_state other ~vault_id:v.id "B" in
        Alcotest.(check int)
          "one generation on" (r.generation + 1) r'.generation);
  ]

let sessions =
  [
    test "a vault that stopped taking proposals only rejects them" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let* _ =
          ok "session"
            (Store.create_session db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"h1" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let* u =
          ok "find" (Store.find_usable_session db ~token_hash:"h1" ~now)
        in
        let slot =
          {
            Store.key = "EXAMPLE_KEY";
            description = None;
            obtain_url = None;
            obtain_instructions = None;
            oauth = None;
          }
        in
        let* p =
          ok "propose"
            (Store.create_proposal db ~session:(Option.get u) ~services:[]
               ~credentials:[ slot ] ~message:None ~now)
        in
        let* _ =
          ok "off"
            (Store.update_vault db ~vault_id:v.id ~proposals_enabled:false ())
        in
        let* view =
          ok "view" (Store.view_proposal db ~vault_id:v.id p.id ~now)
        in
        let* () =
          expect_error "approve" is_forbidden
            (Store.approve_proposal db ~vault_id:v.id p.id ~version:view.version
               ~values:[ ("EXAMPLE_KEY", "sealed") ]
               ~now)
        in
        ok "reject"
          (Store.reject_proposal db ~vault_id:v.id p.id ~reason:None ~now));
    test "an OAuth slot is approved only with its own client, connected"
      (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let* _ =
          ok "session"
            (Store.create_session db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"h1" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let* u =
          ok "find" (Store.find_usable_session db ~token_hash:"h1" ~now)
        in
        let o =
          {
            Store.authorize_url = "https://idp.example/authorize";
            token_url = "https://idp.example/token";
            client_id = "client-1";
            token_auth = `None;
            scopes = [ "read" ];
          }
        in
        let slot key oauth =
          {
            Store.key;
            description = None;
            obtain_url = None;
            obtain_instructions = None;
            oauth;
          }
        in
        let* () =
          expect_error "two OAuth slots" is_invalid
            (Store.create_proposal db ~session:(Option.get u) ~services:[]
               ~credentials:[ slot "A_TOKEN" (Some o); slot "B_TOKEN" (Some o) ]
               ~message:None ~now)
        in
        let* p =
          ok "propose"
            (Store.create_proposal db ~session:(Option.get u) ~services:[]
               ~credentials:[ slot "A_TOKEN" (Some o) ]
               ~message:None ~now)
        in
        let* view =
          ok "view" (Store.view_proposal db ~vault_id:v.id p.id ~now)
        in
        let write ?(key = "A_TOKEN") client =
          {
            Store.oauth_key = key;
            oauth_ciphertext = "sealed";
            oauth_client = client;
            oauth_secrets = { client_secret = None; refresh_token = "sealed" };
            oauth_expires_at = None;
            oauth_authorize_url = o.authorize_url;
          }
        in
        let approve ?oauth () =
          Store.approve_proposal db ?oauth ~vault_id:v.id p.id
            ~version:view.version ~values:[] ~now
        in
        let* () = expect_error "not connected" is_invalid (approve ()) in
        let* () =
          expect_error "another token URL" is_invalid
            (approve
               ~oauth:
                 (write
                    {
                      (Store.slot_client o) with
                      token_url = "https://evil.example/token";
                    })
               ())
        in
        let* () =
          expect_error "another key" is_invalid
            (approve ~oauth:(write ~key:"B_TOKEN" (Store.slot_client o)) ())
        in
        let* r =
          ok "connected" (approve ~oauth:(write (Store.slot_client o)) ())
        in
        (match r with
        | Store.Approved _ -> ()
        | Stale _ -> Alcotest.fail "stale");
        let+ r =
          ok "refresh"
            (Store.get_oauth_refresh db ~vault_id:v.id ~key:"A_TOKEN")
        in
        Alcotest.(check (option string))
          "the slot's token URL" (Some o.token_url)
          (Option.map (fun (r : Store.oauth_refresh) -> r.client.token_url) r));
    test "a session keeps its label" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let* s =
          ok "session"
            (Store.create_session db ~label:"job-42" ~agent_id:a.id
               ~vault_id:v.id ~token_hash:"h1" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        Alcotest.(check (option string)) "created" (Some "job-42") s.label;
        let* listed = ok "list" (Store.list_sessions db ~now ()) in
        Alcotest.(check (list (option string)))
          "listed" [ Some "job-42" ]
          (List.map (fun (s : Store.session) -> s.label) listed);
        let+ u =
          ok "find" (Store.find_usable_session db ~token_hash:"h1" ~now)
        in
        Alcotest.(check (option (option string)))
          "usable" (Some (Some "job-42"))
          (Option.map (fun (u : Store.usable) -> u.label) u));
    test "a session is usable only while valid and granted" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let now = Ptime_clock.now () in
        let* () =
          expect_error "no grant" is_invalid
            (Store.create_session db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"h0" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let* s =
          ok "session"
            (Store.create_session db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"h1" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let usable h when_ =
          let+ u =
            ok "find" (Store.find_usable_session db ~token_hash:h ~now:when_)
          in
          Option.is_some u
        in
        let* u = usable "h1" now in
        Alcotest.(check bool) "usable" true u;
        let* found =
          ok "find" (Store.find_usable_session db ~token_hash:"h1" ~now)
        in
        Alcotest.(check (option (pair string string)))
          "session and agent"
          (Some (s.id, a.id))
          (Option.map
             (fun (u : Store.usable) -> (u.session_id, u.agent_id))
             found);
        let* u = usable "h1" (at 120.) in
        Alcotest.(check bool) "expired" false u;
        let* u = usable "nope" now in
        Alcotest.(check bool) "unknown" false u;
        let* () =
          ok "revoke grant"
            (Store.revoke_grant db ~agent_id:a.id ~vault_id:v.id ~now)
        in
        let* u = usable "h1" now in
        Alcotest.(check bool) "no access" false u;
        let* () =
          ok "grant again" (Store.grant db ~agent_id:a.id ~vault_id:v.id)
        in
        (* Removing the access revoked the session for good. *)
        let* u = usable "h1" now in
        Alcotest.(check bool) "revoked" false u;
        let+ active =
          ok "list" (Store.list_sessions db ~agent_id:a.id ~now ())
        in
        Alcotest.(check int) "none active" 0 (List.length active));
    test "at most 10 active sessions" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let create i =
          Store.create_session db ~agent_id:a.id ~vault_id:v.id
            ~token_hash:(string_of_int i) ~created_by:(Some maker) ~now
            ~expires_at:(at 60.)
        in
        let rec loop i =
          if i = Store.max_active_sessions then Lwt.return_unit
          else
            let* _ = ok "create" (create i) in
            loop (i + 1)
        in
        let* () = loop 0 in
        expect_error "eleventh" is_conflict (create 99));
    test "the most active sessions can be changed" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let create ~max_active i =
          Store.create_session db ~max_active ~agent_id:a.id ~vault_id:v.id
            ~token_hash:(string_of_int i) ~created_by:(Some maker) ~now
            ~expires_at:(at 60.)
        in
        let* _ = ok "first" (create ~max_active:2 0) in
        let* _ = ok "second" (create ~max_active:2 1) in
        let* () = expect_error "third" is_conflict (create ~max_active:2 2) in
        let* _ = ok "more allowed" (create ~max_active:11 3) in
        (* Lowering the limit keeps the sessions; the next one is refused
           with the real count. *)
        let+ r = create ~max_active:1 4 in
        match r with
        | Error (Store.Conflict m) ->
            Alcotest.(check string)
              "message"
              "the agent has 3 active sessions and --max-sessions-per-agent \
               allows 1; revoke one or wait for one to expire"
              m
        | _ -> Alcotest.fail "expected a conflict");
    (* Two servers create sessions at the same time: on PostgreSQL, two
       stores of 10 connections each. The limit holds. *)
    test "the limit holds for sessions created at once" (fun db ->
        Test_db.with_second_store db @@ fun other ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let create i =
          Store.create_session
            (if i mod 2 = 0 then db else other)
            ~agent_id:a.id ~vault_id:v.id ~token_hash:(string_of_int i)
            ~created_by:(Some maker) ~now ~expires_at:(at 60.)
        in
        let* results = Lwt.all (List.init 40 create) in
        let created = List.length (List.filter Result.is_ok results) in
        let refused =
          List.length
            (List.filter
               (function Error e -> is_conflict e | Ok _ -> false)
               results)
        in
        let+ active =
          ok "list" (Store.list_sessions db ~agent_id:a.id ~now ())
        in
        Alcotest.(check int) "created" Store.max_active_sessions created;
        Alcotest.(check int) "refused" (40 - Store.max_active_sessions) refused;
        Alcotest.(check int)
          "active" Store.max_active_sessions (List.length active));
  ]

let agent_tokens =
  [
    test "an agent token works on the vaults its agent has access to" (fun db ->
        let* main, member = maker_vault db in
        let* other =
          ok "other"
            (Store.create_vault db ~created_by:member ~name:"other" ~policy:Deny)
        in
        let user email role =
          ok email
            (Store.create_user db ~email ~password_hash:"h" ~instance_role:role)
        in
        let* owner = user "owner@example.com" Owner in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () =
          ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:main.id)
        in
        let now = Ptime_clock.now () in
        let create ?(by = owner.id) ?expires_at ?(name = "prod") hash =
          Store.create_agent_token db ~agent_id:a.id ~name ~token_hash:hash
            ~created_by:by ~expires_at
        in
        let* () =
          expect_error "a member" is_forbidden (create ~by:member "k0")
        in
        let* () = expect_error "no name" is_invalid (create ~name:" " "k0") in
        let* k = ok "create" (create "k1") in
        Alcotest.(check string) "agent" "bot" k.agent_name;
        let find ?(hash = "k1") vault =
          ok ("find " ^ vault)
            (Store.find_agent_use db ~token_hash:hash ~vault ~now)
        in
        let found ?hash what vault expected =
          let+ u = find ?hash vault in
          Alcotest.(check (option (pair string string)))
            what expected
            (Option.map
               (fun (u : Store.agent_use) -> (u.token_name, u.vault.name))
               u)
        in
        let* () = found "main" "main" (Some ("prod", "main")) in
        (* No access, and no such vault: the same answer. *)
        let* () = found "no access" "other" None in
        let* () = found "no such vault" "nope" None in
        let* () = found ~hash:"k9" "no such token" "main" None in
        let* () =
          ok "grant other" (Store.grant db ~agent_id:a.id ~vault_id:other.id)
        in
        let* () = found "granted" "other" (Some ("prod", "other")) in
        let* () =
          ok "revoke other"
            (Store.revoke_grant db ~agent_id:a.id ~vault_id:other.id ~now)
        in
        let* () = found "access removed" "other" None in
        let* () = found "still on main" "main" (Some ("prod", "main")) in
        (* Its last use, at most every 10 minutes. *)
        let* u = find "main" in
        let* () = ok "touch" (Store.touch_agent_token db (Option.get u) ~now) in
        let* u = find "main" in
        Alcotest.(check bool)
          "last used" true
          ((Option.get u).last_used_at <> None);
        let* _ =
          ok "expired" (create ~name:"old" ~expires_at:(at (-1.)) "k2")
        in
        let* () = found ~hash:"k2" "expired" "main" None in
        let* _ = ok "expiring" (create ~name:"new" ~expires_at:(at 60.) "k3") in
        let* () =
          found ~hash:"k3" "not expired" "main" (Some ("new", "main"))
        in
        let* () =
          expect_error "another agent's" is_not_found
            (Store.delete_agent_token db ~agent_id:"nope" k.id)
        in
        let* () =
          ok "revoke" (Store.delete_agent_token db ~agent_id:a.id k.id)
        in
        let* () = found "revoked" "main" None in
        (* The owner who made it stops being one, or is deleted. *)
        let* second = user "second@example.com" Owner in
        let* _ = ok "second's" (create ~by:second.id "k4") in
        let* () = found ~hash:"k4" "second's" "main" (Some ("prod", "main")) in
        let* _ = ok "demote" (Store.set_instance_role db second.id Member) in
        let* () = found ~hash:"k4" "maker demoted" "main" None in
        let* third = user "third@example.com" Owner in
        let* _ = ok "third's" (create ~by:third.id "k5") in
        let* () = ok "delete user" (Store.delete_user db third.id) in
        let* () = found ~hash:"k5" "maker deleted" "main" None in
        let* tokens =
          ok "list" (Store.list_agent_tokens db ~agent_id:a.id ())
        in
        Alcotest.(check (list string))
          "left" [ "new"; "old" ]
          (List.map (fun (k : Store.agent_token) -> k.name) tokens);
        Alcotest.(check (list (option string)))
          "their maker"
          [ Some "owner@example.com"; Some "owner@example.com" ]
          (List.map (fun (k : Store.agent_token) -> k.created_by_email) tokens);
        let* events =
          ok "audit"
            (Store.list_audit db
               { Store.audit_filter with audit_target = Some "prod" })
        in
        Alcotest.(check (list string))
          "recorded"
          [
            "agent_token.delete";
            "agent_token.create";
            "agent_token.delete";
            "agent_token.create";
            "agent_token.delete";
            "agent_token.create";
          ]
          (List.map (fun (e : Store.audit_event) -> e.event_action) events);
        let* () = ok "delete agent" (Store.delete_agent db ~agent_id:a.id) in
        let+ tokens = ok "list" (Store.list_agent_tokens db ()) in
        Alcotest.(check int) "gone with the agent" 0 (List.length tokens));
  ]

let run_tokens =
  [
    test "a run token revokes only its own sessions" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let now = Ptime_clock.now () in
        let create_token hash =
          Store.create_run_token db ~name:"laptop" ~agent_id:a.id ~vault_id:v.id
            ~token_hash:hash ~created_by:(Some maker) ~expires_at:None
        in
        let* () = expect_error "no grant" is_invalid (create_token "r0") in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let* r = ok "token" (create_token "r1") in
        Alcotest.(check string) "agent" "bot" r.agent_name;
        Alcotest.(check string) "vault" "main" r.vault_name;
        let* found =
          ok "find" (Store.find_run_token db ~token_hash:"r1" ~now)
        in
        Alcotest.(check (option string))
          "found" (Some r.id)
          (Option.map (fun (r : Store.run_token) -> r.id) found);
        let* expired =
          ok "expired"
            (Store.create_run_token db ~name:"old" ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"r2" ~created_by:(Some maker)
               ~expires_at:(Some (at (-1.))))
        in
        let* found =
          ok "find expired" (Store.find_run_token db ~token_hash:"r2" ~now)
        in
        Alcotest.(check bool) "expired" true (found = None);
        let session hash run_token_id =
          ok "session"
            (Store.create_session ?run_token_id db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:hash ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let* mine = session "s1" (Some r.id) in
        let* other = session "s2" None in
        let* () =
          expect_error "another session" is_not_found
            (Store.revoke_session ~run_token_id:r.id db other.id ~now)
        in
        let* () =
          ok "own session"
            (Store.revoke_session ~run_token_id:r.id db mine.id ~now)
        in
        let* _ = session "s3" (Some r.id) in
        let* () =
          expect_error "another agent" is_not_found
            (Store.delete_run_token db ~agent_id:"nope" r.id ~now)
        in
        let* () = ok "delete" (Store.delete_run_token db r.id ~now) in
        let* found =
          ok "find deleted" (Store.find_run_token db ~token_hash:"r1" ~now)
        in
        Alcotest.(check bool) "deleted" true (found = None);
        let* active =
          ok "list" (Store.list_sessions db ~agent_id:a.id ~now ())
        in
        Alcotest.(check (list string))
          "the token's sessions are revoked" [ other.id ]
          (List.map (fun (s : Store.session) -> s.id) active);
        let* tokens = ok "tokens" (Store.list_run_tokens db ()) in
        Alcotest.(check (list string))
          "left" [ expired.id ]
          (List.map (fun (r : Store.run_token) -> r.id) tokens);
        let* () = ok "delete agent" (Store.delete_agent db ~agent_id:a.id) in
        let+ tokens = ok "tokens" (Store.list_run_tokens db ()) in
        Alcotest.(check int) "gone with the agent" 0 (List.length tokens));
  ]

let users =
  [
    test "link URLs link once, before they expire" (fun db ->
        let* a =
          ok "a"
            (Store.create_user db ~email:"a@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let iss = "https://idp.example" and now = Ptime_clock.now () in
        let* l =
          ok "create"
            (Store.create_link_url db ~user_id:a.id ~token_hash:"lh"
               ~created_by:a.id ~expires_at:(at 3600.))
        in
        let* found = ok "find" (Store.find_link_url db ~token_hash:"lh" ~now) in
        Alcotest.(check (option string))
          "found" (Some a.id)
          (Option.map (fun (l : Store.link_url) -> l.user_id) found);
        let* i =
          ok "redeem"
            (Store.redeem_link_url db ~id:l.id ~now ~issuer:iss ~subject:"s1"
               ~email:None)
        in
        Alcotest.(check string) "linked to" a.id i.user_id;
        let* () =
          expect_error "twice" is_not_found
            (Store.redeem_link_url db ~id:l.id ~now ~issuer:iss ~subject:"s2"
               ~email:None)
        in
        let* gone =
          ok "find used" (Store.find_link_url db ~token_hash:"lh" ~now)
        in
        Alcotest.(check bool) "used" true (gone = None);
        let* old =
          ok "expired"
            (Store.create_link_url db ~user_id:a.id ~token_hash:"old"
               ~created_by:a.id ~expires_at:(at (-1.)))
        in
        let* none =
          ok "find expired" (Store.find_link_url db ~token_hash:"old" ~now)
        in
        Alcotest.(check bool) "expired" true (none = None);
        let* () =
          expect_error "redeem expired" is_not_found
            (Store.redeem_link_url db ~id:old.id ~now ~issuer:iss ~subject:"s3"
               ~email:None)
        in
        (* An identity linked already: the URL stays usable. *)
        let* l2 =
          ok "create 2"
            (Store.create_link_url db ~user_id:a.id ~token_hash:"l2"
               ~created_by:a.id ~expires_at:(at 3600.))
        in
        let* () =
          expect_error "linked already" is_conflict
            (Store.redeem_link_url db ~id:l2.id ~now ~issuer:iss ~subject:"s1"
               ~email:None)
        in
        let+ kept = ok "kept" (Store.find_link_url db ~token_hash:"l2" ~now) in
        Alcotest.(check bool) "kept" true (kept <> None));
    test "link URLs end when their maker is no longer an owner" (fun db ->
        let user email =
          ok email
            (Store.create_user db ~email ~password_hash:"h" ~instance_role:Owner)
        in
        let now = Ptime_clock.now () in
        let* first = user "first@example.com" in
        let* bob = user "bob@example.com" in
        let create ?(expires = 3600.) maker hash =
          ok hash
            (Store.create_link_url db ~user_id:bob.id ~token_hash:hash
               ~created_by:maker ~expires_at:(at expires))
        in
        let found hash =
          let+ l = ok "find" (Store.find_link_url db ~token_hash:hash ~now) in
          l <> None
        in
        let redeem ?(subject = "s") (l : Store.link_url) =
          Store.redeem_link_url db ~id:l.id ~now ~issuer:"https://idp.example"
            ~subject ~email:None
        in
        let sql query id (module C : Caqti_lwt.CONNECTION) =
          C.exec
            Caqti_request.Infix.((Caqti_type.string ->. Caqti_type.unit) query)
            id
        in
        let demoted = "UPDATE users SET instance_role = 'member' WHERE id = ?"
        and deleted = "DELETE FROM users WHERE id = ?" in
        let raw query id = ok query (Store.in_transaction db (sql query id)) in
        let role role id =
          Lwt.map ignore (ok "role" (Store.set_instance_role db id role))
        in
        let* firsts = create first.id "first's" in
        let ended what change =
          let* maker = user (what ^ "@example.com") in
          let* l = create maker.id what in
          let* before = found what in
          Alcotest.(check bool) (what ^ ": before") true before;
          (* Still an owner: nothing ends. *)
          let* () = role Owner maker.id in
          let* before = found what in
          Alcotest.(check bool) (what ^ ": still an owner") true before;
          let* () = change maker.id in
          let* after = found what in
          Alcotest.(check bool) (what ^ ": after") false after;
          let+ () = expect_error what is_not_found (redeem l) in
          (maker, l)
        in
        let* maker, l = ended "demoted" (role Member) in
        let* () = role Owner maker.id in
        let* () = expect_error "an owner again" is_not_found (redeem l) in
        let* _ =
          ended "no-access" (fun id ->
              let* _ = create ~expires:(-1.) id "expired" in
              role No_access id)
        in
        let* _ =
          ended "deleted" (fun id -> ok "delete" (Store.delete_user db id))
        in
        (* The role is gone, and the URL is still there. *)
        let* _ = ended "left-demoted" (raw demoted) in
        let* _ = ended "left-deleted" (raw deleted) in
        (* Saved by another server first. *)
        let* () =
          Lwt_list.iter_s
            (fun query ->
              let* maker =
                user (string_of_int (Hashtbl.hash query) ^ "@example.com")
              in
              let* l = create maker.id query in
              expect_error query is_not_found
                (Test_db.while_locked db (sql query maker.id) (fun () ->
                     redeem l)))
            [ demoted; deleted ]
        in
        let* n = ok "count" (Store.count_link_urls db ~now) in
        Alcotest.(check (option int))
          "the first owner's" (Some 1)
          (List.assoc_opt first.id n);
        let* i = ok "the first owner's" (redeem firsts) in
        Alcotest.(check string) "linked to" bob.id i.user_id;
        let+ events =
          ok "audit"
            (Store.list_audit db
               {
                 Store.audit_filter with
                 audit_action = Some "user.link_url_delete";
               })
        in
        Alcotest.(check (list (pair (option string) string)))
          "recorded"
          [
            (Some bob.email, {|{"reason":"user.delete"}|});
            (Some bob.email, {|{"reason":"user.role"}|});
            (Some bob.email, {|{"reason":"user.role"}|});
          ]
          (List.map
             (fun (e : Store.audit_event) ->
               (e.event_target_name, Yojson.Safe.to_string e.event_changes))
             events));
    test "unused link URLs are listed, and revoked" (fun db ->
        let user email =
          ok email
            (Store.create_user db ~email ~password_hash:"h" ~instance_role:Owner)
        in
        let* ann = user "ann@example.com" in
        let* bob = user "bob@example.com" in
        let* left = user "left@example.com" in
        let now = Ptime_clock.now () in
        let create ?(expires = 3600.) (maker : Store.user) (u : Store.user) =
          (* Each has a time of its own. *)
          let* () = Lwt_unix.sleep 0.002 in
          ok "create"
            (Store.create_link_url db ~user_id:u.id
               ~token_hash:(string_of_float expires) ~created_by:maker.id
               ~expires_at:(at expires))
        in
        let* first = create ann bob ~expires:3601. in
        let* second = create bob bob ~expires:3602. in
        let* third = create ann ann ~expires:3603. in
        let* expired = create ann bob ~expires:(-1.) in
        let* lefts = create left bob in
        let* () =
          ok "left"
            (Store.in_transaction db (fun (module C : Caqti_lwt.CONNECTION) ->
                 C.exec
                   Caqti_request.Infix.(
                     (Caqti_type.string ->. Caqti_type.unit)
                       "UPDATE users SET instance_role = 'member' WHERE id = ?")
                   left.id))
        in
        let* fourth = create bob bob ~expires:3604. in
        let* fifth = create ann bob ~expires:3605. in
        let listed what ?user_id expected =
          let+ l = ok what (Store.list_link_urls ?user_id db ~now) in
          Alcotest.(check (list string))
            what
            (List.map (fun (l : Store.link_url) -> l.id) expected)
            (List.map (fun (l : Store.link_url) -> l.id) l);
          l
        in
        let* l = listed "all" [ first; second; third; fourth; fifth ] in
        let l = List.hd l in
        Alcotest.(check (list string))
          "whose and by whom"
          [ bob.id; "bob@example.com"; "ann@example.com" ]
          [ l.user_id; l.email; l.created_by_email ];
        Alcotest.(check bool) "as it was created" true (l = first);
        Alcotest.(check bool)
          "created" true
          (Ptime.is_later l.created_at ~than:now
          && not (Ptime.is_later l.created_at ~than:second.created_at));
        Alcotest.(check (float 1.))
          "expires" 3601.
          (Ptime.Span.to_float_s (Ptime.diff l.expires_at now));
        let* _ =
          listed "bob's" ~user_id:bob.id [ first; second; fourth; fifth ]
        in
        let revoke ?user_id (l : Store.link_url) =
          Store.delete_link_url ?user_id db ~now l.id
        in
        let refused what ?user_id l =
          expect_error what is_not_found (revoke ?user_id l)
        in
        let* () = refused "another user's" ~user_id:ann.id first in
        let* () = refused "expired" expired in
        let* () = refused "of a former owner" lefts in
        let* () = ok "revoke" (revoke first) in
        let* () = ok "revoke bob's" (revoke ~user_id:bob.id second) in
        let* () = refused "twice" first in
        let* _ = listed "after" [ third; fourth; fifth ] in
        let+ events =
          ok "audit"
            (Store.list_audit db
               {
                 Store.audit_filter with
                 audit_action = Some "user.link_url_delete";
               })
        in
        Alcotest.(check (list (triple (option string) (option string) string)))
          "recorded, the last first"
          (List.map
             (fun (l : Store.link_url) ->
               ( Some bob.id,
                 Some "bob@example.com",
                 Printf.sprintf {|{"expires_at":"%s"}|}
                   (Ptime.to_rfc3339 ~tz_offset_s:0 l.expires_at) ))
             [ second; first ])
          (List.map
             (fun (e : Store.audit_event) ->
               ( e.event_target_id,
                 e.event_target_name,
                 Yojson.Safe.to_string e.event_changes ))
             events));
    (* Two servers (two stores on PostgreSQL) at once. *)
    test "a link URL is revoked or used, once" (fun db ->
        Test_db.with_second_store db @@ fun other ->
        let* a =
          ok "a"
            (Store.create_user db ~email:"a@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let now = Ptime_clock.now () in
        let create hash =
          ok "create"
            (Store.create_link_url db ~user_id:a.id ~token_hash:hash
               ~created_by:a.id ~expires_at:(at 3600.))
        in
        let revoke s (l : Store.link_url) = Store.delete_link_url s ~now l.id
        and use s (l : Store.link_url) =
          Lwt_result.map ignore
            (Store.redeem_link_url s ~id:l.id ~now ~issuer:"https://idp.example"
               ~subject:l.id ~email:None)
        in
        let once what (l : Store.link_url) calls =
          let+ results = Lwt_list.map_p (fun f -> f l) calls in
          Alcotest.(check int)
            (what ^ ": one succeeds") 1
            (List.length (List.filter Result.is_ok results));
          Alcotest.(check bool)
            (what ^ ": the others find none")
            true
            (List.for_all
               (function Ok () -> true | Error e -> is_not_found e)
               results)
        in
        let recorded () =
          let+ l = ok "audit" (Store.list_audit db Store.audit_filter) in
          let count action =
            List.length
              (List.filter
                 (fun (e : Store.audit_event) -> e.event_action = action)
                 l)
          in
          (count "user.link_url_delete", count "identity.link")
        in
        let* l = create "revoked" in
        let* () =
          once "revoked" l
            (List.concat (List.init 10 (fun _ -> [ revoke db; revoke other ])))
        in
        let* n = recorded () in
        Alcotest.(check (pair int int)) "recorded once" (1, 0) n;
        let* () =
          Lwt_list.iter_s
            (fun i ->
              let* l = create (string_of_int i) in
              once "revoked or used" l
                (if i mod 2 = 0 then [ revoke db; use other ]
                 else [ use db; revoke other ]))
            (List.init 10 Fun.id)
        in
        let* deleted, linked = recorded () in
        Alcotest.(check int) "one record each" 11 (deleted + linked);
        let* ids = ok "identities" (Store.list_identities ~user_id:a.id db) in
        Alcotest.(check int) "linked by those used" linked (List.length ids);
        (* Gone between the page and the button. *)
        let* l = create "gone" in
        let gone (module C : Caqti_lwt.CONNECTION) =
          C.exec
            Caqti_request.Infix.(
              (Caqti_type.string ->. Caqti_type.unit)
                "DELETE FROM identity_link_urls WHERE id = ?")
            l.id
        in
        let* () =
          expect_error "gone" is_not_found
            (Test_db.while_locked db gone (fun () -> revoke db l))
        in
        let+ after, _ = recorded () in
        Alcotest.(check int) "gone: not recorded" deleted after);
    test "unlinking ends the user's UI sessions" (fun db ->
        let* a =
          ok "a"
            (Store.create_user db ~email:"a@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let now = Ptime_clock.now () in
        let* i =
          ok "link"
            (Store.link_identity db ~user_id:a.id ~issuer:"https://idp.example"
               ~subject:"s1" ~email:None)
        in
        let* _ =
          ok "other"
            (Store.link_identity db ~user_id:a.id ~issuer:"https://idp.example"
               ~subject:"s2" ~email:None)
        in
        let* () =
          ok "s1"
            (Store.create_ui_session db ~user_id:a.id ~token_hash:"t1"
               ~expires_at:(at 3600.))
        in
        let* () =
          ok "s2"
            (Store.create_ui_session db ~user_id:a.id ~token_hash:"t2"
               ~expires_at:(at 3600.))
        in
        let* l = ok "list" (Store.list_identities ~user_id:a.id db) in
        Alcotest.(check int) "two" 2 (List.length l);
        let* () =
          expect_error "another user's" is_not_found
            (Store.delete_identity db ~user_id:"nobody" i.id)
        in
        let* () =
          ok "unlink"
            (Store.delete_identity db ~keep_hash:"t2" ~user_id:a.id i.id)
        in
        let* l = ok "list" (Store.list_identities db) in
        Alcotest.(check int) "one" 1 (List.length l);
        let* s1 = ok "t1" (Store.find_ui_session db ~token_hash:"t1" ~now) in
        let+ s2 = ok "t2" (Store.find_ui_session db ~token_hash:"t2" ~now) in
        Alcotest.(check bool) "ended" true (s1 = None);
        Alcotest.(check bool) "kept" true (s2 <> None));
    test "identities at a provider log in as their user" (fun db ->
        let* a =
          ok "a"
            (Store.create_user db ~email:"a@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* b =
          ok "b"
            (Store.create_user db ~email:"b@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let iss = "https://idp.example" and now = Ptime_clock.now () in
        let* none =
          ok "unlinked" (Store.login_identity db ~issuer:iss ~subject:"s1" ~now)
        in
        Alcotest.(check bool) "unlinked" true (none = None);
        let* i =
          ok "link"
            (Store.link_identity db ~user_id:a.id ~issuer:iss ~subject:"s1"
               ~email:(Some "a@idp.example"))
        in
        Alcotest.(check bool) "not logged in yet" true (i.last_login_at = None);
        let* () =
          expect_error "linked to another" is_conflict
            (Store.link_identity db ~user_id:b.id ~issuer:iss ~subject:"s1"
               ~email:None)
        in
        let* other_issuer =
          ok "same subject at another issuer"
            (Store.login_identity db ~issuer:"https://other.example"
               ~subject:"s1" ~now)
        in
        Alcotest.(check bool) "other issuer" true (other_issuer = None);
        let* u =
          ok "login" (Store.login_identity db ~issuer:iss ~subject:"s1" ~now)
        in
        Alcotest.(check (option string))
          "user" (Some a.id)
          (Option.map (fun (u : Store.user) -> u.id) u);
        let* () = ok "delete a" (Store.delete_user db a.id) in
        let+ gone =
          ok "after delete"
            (Store.login_identity db ~issuer:iss ~subject:"s1" ~now)
        in
        Alcotest.(check bool) "deleted with the user" true (gone = None));
    test "users and tokens" (fun db ->
        let* u =
          ok "user"
            (Store.create_user db ~email:"a@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* () =
          expect_error "last owner" is_conflict (Store.delete_user db u.id)
        in
        let* () =
          expect_error "same email" is_conflict
            (Store.create_user db ~email:"A@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* by_email =
          ok "by email" (Store.find_user_by_email db "A@Example.COM")
        in
        Alcotest.(check (option string))
          "case is ignored" (Some u.id)
          (Option.map (fun (u : Store.user) -> u.id) by_email);
        (* Letters beyond ASCII are compared as they are. *)
        let* e =
          ok "accented"
            (Store.create_user db ~email:"\xc3\x89lodie@example.com"
               ~password_hash:"h" ~instance_role:Owner)
        in
        let* by_email =
          ok "by accented email"
            (Store.find_user_by_email db "\xc3\x89lodie@Example.com")
        in
        Alcotest.(check (option string))
          "accented" (Some e.id)
          (Option.map (fun (u : Store.user) -> u.id) by_email);
        let* t =
          ok "token"
            (Store.create_api_token db ~user_id:u.id ~name:"terraform"
               ~token_hash:"th" ~expires_at:None)
        in
        let now = Ptime_clock.now () in
        let* found =
          ok "find" (Store.find_api_token db ~token_hash:"th" ~now)
        in
        Alcotest.(check (option string))
          "user" (Some u.id)
          (Option.map (fun ((u : Store.user), _) -> u.id) found);
        let* () =
          ok "delete token" (Store.delete_api_token db ~user_id:u.id t.id)
        in
        let* found =
          ok "find" (Store.find_api_token db ~token_hash:"th" ~now)
        in
        Alcotest.(check bool) "gone" true (found = None);
        let* () =
          ok "ui"
            (Store.create_ui_session db ~user_id:u.id ~token_hash:"ui"
               ~expires_at:(at 60.))
        in
        let* found =
          ok "find ui" (Store.find_ui_session db ~token_hash:"ui" ~now)
        in
        Alcotest.(check bool) "ui" true (found <> None);
        let+ found =
          ok "expired ui"
            (Store.find_ui_session db ~token_hash:"ui" ~now:(at 120.))
        in
        Alcotest.(check bool) "expired" true (found = None));
  ]

let logs =
  [
    test "insert, filter, trim" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let entry i : Store.log_entry =
          {
            log_id = 0;
            time = at (float_of_int (i - 100));
            vault_id = v.id;
            agent_name = "bot";
            session_id = None;
            session_label = (if i < 3 then Some "job-1" else None);
            meth = "GET";
            scheme = "https";
            host = "api.example.com";
            port = 443;
            path = "/x";
            service_name = (if i mod 2 = 0 then Some "api" else None);
            decision = (if i mod 2 = 0 then "injected" else "denied");
            credential_keys = (if i mod 2 = 0 then [ "TOKEN" ] else []);
            status = (if i mod 2 = 0 then 200 else 403);
            upstream_status = None;
            error = None;
            duration_ms = 1;
            request_bytes = 0;
            response_bytes = 0;
            agent_token_id = None;
            agent_token_name = None;
          }
        in
        let rec insert i =
          if i = 10 then Lwt.return_unit
          else
            let* () = ok "insert" (Store.insert_log db (entry i)) in
            insert (i + 1)
        in
        let* () = insert 0 in
        let* all =
          ok "all" (Store.list_logs db ~vault_id:v.id Store.default_filter)
        in
        Alcotest.(check int) "all" 10 (List.length all);
        Alcotest.(check (list string))
          "keys" [ "TOKEN" ] (List.hd (List.rev all)).credential_keys;
        let* denied =
          ok "denied"
            (Store.list_logs db ~vault_id:v.id
               { Store.default_filter with status = Some 403 })
        in
        Alcotest.(check int) "denied" 5 (List.length denied);
        let* labelled =
          ok "labelled"
            (Store.list_logs db ~vault_id:v.id
               { Store.default_filter with label = Some "job-1" })
        in
        Alcotest.(check (list (option string)))
          "by label"
          [ Some "job-1"; Some "job-1"; Some "job-1" ]
          (List.map (fun (l : Store.log_entry) -> l.session_label) labelled);
        let* page =
          ok "page"
            (Store.list_logs db ~vault_id:v.id
               {
                 Store.default_filter with
                 limit = 3;
                 before_id = Some (List.hd all).log_id;
               })
        in
        Alcotest.(check int) "page" 3 (List.length page);
        let* () =
          ok "trim"
            (Store.trim_logs db ~older_than:(at (-95.)) ~max_rows_per_vault:3)
        in
        let+ left =
          ok "left" (Store.list_logs db ~vault_id:v.id Store.default_filter)
        in
        Alcotest.(check int) "left" 3 (List.length left));
  ]

let log_bytes =
  [
    test "bytes that are not UTF-8 are logged as %XX" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let bad = "/x\xff\x00" in
        let entry : Store.log_entry =
          {
            log_id = 0;
            time = at 0.;
            vault_id = v.id;
            agent_name = "bot";
            session_id = None;
            session_label = Some "job\xc3";
            meth = "G\x00T";
            scheme = "https";
            host = "h\xfe.example.com";
            port = 443;
            path = bad;
            service_name = Some "caf\xc3\xa9";
            decision = "error";
            credential_keys = [];
            status = 502;
            upstream_status = None;
            error = Some bad;
            duration_ms = 1;
            request_bytes = 0;
            response_bytes = 0;
            agent_token_id = None;
            agent_token_name = None;
          }
        in
        let* () = ok "insert" (Store.insert_log db entry) in
        let+ l =
          ok "list" (Store.list_logs db ~vault_id:v.id Store.default_filter)
        in
        match l with
        | [ l ] ->
            Alcotest.(check string) "path" "/x%FF%00" l.path;
            Alcotest.(check string) "method" "G%00T" l.meth;
            Alcotest.(check string) "host" "h%FE.example.com" l.host;
            Alcotest.(check (option string)) "error" (Some "/x%FF%00") l.error;
            Alcotest.(check (option string))
              "label" (Some "job%C3") l.session_label;
            Alcotest.(check (option string))
              "UTF-8 is kept" (Some "caf\xc3\xa9") l.service_name
        | _ -> Alcotest.fail "one row expected");
  ]

(* A migration on main is never changed: its statements are pinned here by
   their SHA-256. A pull request that adds a version adds its line. *)
let pinned_migrations =
  [
    ( 1,
      "fcefd13ecbfafe9b1ce4acc9b07fd8acab1b3671e569b7fddbb9518f3cfab955",
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" );
    ( 2,
      "337ea5116a10d75952296a605235c8e04ea5afeab51cd7f03bc7e6913031db5a",
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" );
    ( 3,
      "044ddfc467ac68fc36eeb16565990622bc0433204ba86380e137371d90c21273",
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" );
    ( 4,
      "bcfde52362a349692a50790d09e4bfa11756e97d8bb50c4363350409c350653f",
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" );
    ( 5,
      "5b15c7fc77929b576c52a8e64a40ee55b23048daca4b309072cf006743f0207a",
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" );
    ( 6,
      "1e268e5398fb082fa5883abd64ed3a61f0908413afee80248bc31e1f269aa07d",
      "05f1a02c01f5408d63bf7faf97bea603dcdfdeeac1c68c797622a7b475fb2f48" );
    ( 7,
      "b155888b6422ca2a1d3ae6e47b70e76b9f48790a2615f2f569b11b0b9d1b6bb8",
      "b155888b6422ca2a1d3ae6e47b70e76b9f48790a2615f2f569b11b0b9d1b6bb8" );
    ( 8,
      "d0e975e0e9091c0670ea402b1e15842a3315a96bb2406ba9892429a1680b27d3",
      "af1750084fc0d25912f89272374d646053924ca49f6ef2576486a600c759df9c" );
    ( 9,
      "981a13e3964ce58e8b548df2adf53016630caebfdf173c732e5a56cec10e327a",
      "e8aca9d01a1db0defc133d117d1fb0c4847ee769e5631344b8a610e6e1b05bce" );
    ( 10,
      "a5d3b51bfb8cff748d4ef90240e5f32ccc22e5d20934834f96b5f7ebec34b1a6",
      "b4bbd80ab3e6c3d59bd0a70bce63b0f6392051cb6f0ce35b770a333db8bc3487" );
    ( 11,
      "c555c36e0fb0da7f8271de117438393c49b41d15ed34fb1b1612ef51204805c8",
      "1c82a36b33050254a10390b7f3bdce0422ca7bbf676806f8b14892df63afc485" );
    ( 12,
      "6e72557b1ff48d8654dba5fed50c15e903fa1af8693f39b03fa2320940550607",
      "3d1c31e0c1734f2409e1ac6cea4aa03fbb87123ee0e95566a29930dd49e8cf98" );
    ( 13,
      "d8a6f4b5cac92b9e443b473290250261aa5e9b3127ecc0a383e65aabf6296f65",
      "fde3888e9ae550d0b1951d4335d07d6b7d23e07adbb23e2cf7ab6c87b4d30b17" );
    ( 14,
      "8e23bffd5cef2ed01c327e0916f2756b46a48544da2d8bf223fc1990c536b30f",
      "e06df33e293e14b016cc0cecc4a810a9d6b1843202d2defe6252a4e8524ee3f7" );
  ]

let migration_hash statements =
  Digestif.SHA256.(to_hex (digest_string (String.concat "\x00" statements)))

let pinning =
  [
    Alcotest_lwt.test_case "merged migrations do not change" `Quick (fun _ () ->
        List.iter
          (fun (version, sqlite, postgres) ->
            let m = List.nth Schema.migrations (version - 1) in
            Alcotest.(check string)
              (Printf.sprintf "SQLite %d" version)
              sqlite
              (migration_hash m.Schema.sqlite);
            Alcotest.(check string)
              (Printf.sprintf "PostgreSQL %d" version)
              postgres
              (migration_hash m.Schema.postgres))
          pinned_migrations;
        Alcotest.(check int)
          "every version is pinned" Schema.version
          (List.length pinned_migrations);
        Lwt.return_unit);
  ]

(* Many requests at once: the pool opens new connections while others
   write, and transactions that read then write meet each other. None of
   them may fail with "database is locked". *)
let concurrency =
  [
    (* caqti closes a connection after 100 uses and opens a new one for the
       next request, maybe while the old one still closes. Requests that
       arrive at any time, like those of the server, must still succeed. *)
    Alcotest_lwt.test_case "requests that arrive while connections turn over"
      `Quick (fun _ () ->
        Test_db.with_store (fun db ->
            let one i =
              let* () = Lwt_unix.sleep (float_of_int i *. 0.0002) in
              let name = Printf.sprintf "vault-%d" i in
              let* v = ok "create" (Store.create_vault db ~name ~policy:Deny) in
              let* _ =
                ok "update"
                  (Store.update_vault db ~vault_id:v.id ~policy:Passthrough ())
              in
              let+ _ = ok "list" (Store.list_vaults db) in
              ()
            in
            Lwt.join (List.init 2000 one)));
    (* Two stores on one file, as when a keystile command runs next to the
       server. A transaction that reads, then writes, waits for the other
       store's write instead of failing. *)
    Alcotest_lwt.test_case "two stores on one file" `Quick (fun _ () ->
        with_file (fun db path ->
            let* other = ok "open again" (Store.open_file path) in
            let* v =
              ok "create" (Store.create_vault db ~name:"shared" ~policy:Deny)
            in
            let work db policy =
              let rec go k =
                if k = 0 then Lwt.return_unit
                else
                  let* _ =
                    ok "update"
                      (Store.update_vault db ~vault_id:v.id ~policy ())
                  in
                  go (k - 1)
              in
              go 300
            in
            let* () = Lwt.join [ work db Passthrough; work other Deny ] in
            Store.close other));
  ]

let contains ~sub s =
  let n = String.length sub in
  let rec go i =
    i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
  in
  go 0

(* The connection string's password never shows in an error. *)
let database_urls =
  [
    Alcotest_lwt.test_case "errors hide the password" `Quick (fun _ () ->
        let url =
          Uri.of_string
            "postgresql://keystile:pa%3Ass-w0rd@127.0.0.1:1/keystile?password=other-secret&connect_timeout=2"
        in
        let+ r = Store.open_url url in
        match r with
        | Ok _ -> Alcotest.fail "connected to port 1"
        | Error e ->
            let m = Store.error_message e in
            List.iter
              (fun secret ->
                if contains ~sub:secret m then
                  Alcotest.failf "%S shows in %S" secret m)
              [ "pa:ss-w0rd"; "pa%3Ass-w0rd"; "other-secret" ]);
    Alcotest_lwt.test_case "redacted URL" `Quick (fun _ () ->
        let check url expected =
          Alcotest.(check string)
            url expected
            (Store.redacted_url (Uri.of_string url))
        in
        check "postgresql://u:secret@db.example.com/k?sslmode=require"
          "postgresql://u:***@db.example.com/k?sslmode=require";
        check "postgres://u@db/k?password=secret"
          "postgres://u@db/k?password=***";
        check "postgresql:///k?host=/run/postgresql"
          "postgresql:///k?host=/run/postgresql";
        Lwt.return_unit);
    Alcotest_lwt.test_case "other schemes are refused" `Quick (fun _ () ->
        let+ r = Store.open_url (Uri.of_string "mysql://u:secret@db/k") in
        match r with
        | Ok _ -> Alcotest.fail "opened"
        | Error e ->
            Alcotest.(check bool)
              "no secret" false
              (contains ~sub:"secret" (Store.error_message e)));
  ]

(* On PostgreSQL: a transaction whose connection is cut off in the middle
   fails, and writes nothing: caqti must not reconnect and run the rest
   outside it. And the read-only store of doctor does not write. *)
let cut_off =
  match Test_db.postgres with
  | None -> []
  | Some _ ->
      let open Caqti_request.Infix in
      [
        test "a transaction cut off writes nothing" (fun db ->
            let url = Option.get (Test_db.current_url ()) in
            let* r =
              Store.in_transaction db (fun (module C : Caqti_lwt.CONNECTION) ->
                  Lwt.bind
                    (C.find
                       ((Caqti_type.unit ->! Caqti_type.int)
                          "SELECT pg_backend_pid()")
                       ())
                    (function
                      | Error _ as e -> Lwt.return e
                      | Ok pid ->
                          let* killer = Caqti_lwt_unix.connect url in
                          let* () =
                            match killer with
                            | Error e -> Alcotest.fail (Caqti_error.show e)
                            | Ok (module K : Caqti_lwt.CONNECTION) ->
                                let* r =
                                  K.find
                                    ((Caqti_type.int ->! Caqti_type.bool)
                                       "SELECT pg_terminate_backend(CAST(? AS \
                                        INTEGER))")
                                    pid
                                in
                                (match r with
                                | Ok b ->
                                    Alcotest.(check bool) "terminated" true b
                                | Error e -> Alcotest.fail (Caqti_error.show e));
                                K.disconnect ()
                          in
                          C.exec
                            ((Caqti_type.unit ->. Caqti_type.unit)
                               "INSERT INTO settings (key, value) VALUES \
                                ('cut', 'x')")
                            ()))
            in
            Alcotest.(check bool) "failed" true (Result.is_error r);
            let+ v = ok "read" (Store.get_setting db "cut") in
            Alcotest.(check (option string)) "nothing written" None v);
        test "doctor's connections only read" (fun db ->
            let url = Option.get (Test_db.current_url ()) in
            let* ro = ok "open" (Store.open_url_read_only url) in
            let* v = ok "version" (Store.schema_version ro) in
            Alcotest.(check int) "version" Store.latest_schema_version v;
            let* r = Store.set_setting ro "k" "v" in
            let* () = Store.close ro in
            Alcotest.(check bool) "refused" true (Result.is_error r);
            let+ v = ok "read" (Store.get_setting db "k") in
            Alcotest.(check (option string)) "nothing written" None v);
      ]

let roles =
  [
    Alcotest_lwt.test_case "the owners so far stay owners and join no vault"
      `Quick (fun _ () ->
        Test_db.with_empty @@ fun url ~open_store ->
        let* c = Caqti_lwt_unix.connect url in
        let (module C : Caqti_lwt.CONNECTION) =
          match c with
          | Ok c -> c
          | Error e -> Alcotest.fail (Caqti_error.show e)
        in
        let postgres = Store.is_postgres_url url in
        let exec s =
          let+ r =
            C.exec
              (Caqti_request.Infix.(Caqti_type.(unit ->. unit)) ~oneshot:true s)
              ()
          in
          match r with
          | Ok () -> ()
          | Error e -> Alcotest.fail (Caqti_error.show e)
        in
        let t0 = "'2026-01-01T00:00:00.000000Z'" in
        (* Version 8, with an owner and two vaults. *)
        let* () =
          Lwt_list.iter_s exec
            (List.concat_map
               (fun (m : Schema.migration) ->
                 if postgres then m.postgres else m.sqlite)
               (List.filteri (fun i _ -> i < 8) Schema.migrations)
            @ [
                "CREATE TABLE schema_version (version INTEGER NOT NULL)";
                "INSERT INTO schema_version VALUES (8)";
                Printf.sprintf
                  "INSERT INTO users VALUES ('u', 'a@example.com', 'h', \
                   'owner', %s)"
                  t0;
                Printf.sprintf
                  "INSERT INTO vaults VALUES ('v1', 'main', 'deny', %s, %s), \
                   ('v2', 'other', 'deny', %s, %s)"
                  t0 t0 t0 t0;
              ])
        in
        let* () = C.disconnect () in
        let* db = ok "open" (open_store ()) in
        let* u = ok "user" (Store.get_user db "u") in
        let* vaults = ok "vaults" (Store.list_vaults ~member:"u" db) in
        let+ () = Store.close db in
        Alcotest.(check bool) "owner" true (u.instance_role = Role.Owner);
        Alcotest.(check (list string))
          "member of" []
          (List.map (fun (v : Store.vault) -> v.name) vaults));
    test "sessions and run tokens need their maker in the vault" (fun db ->
        let is_forbidden = function Store.Forbidden _ -> true | _ -> false in
        let* o =
          ok "owner"
            (Store.create_user db ~email:"o@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let session hash created_by =
          Store.create_session db ~agent_id:a.id ~vault_id:v.id ~token_hash:hash
            ~created_by ~now ~expires_at:(at 60.)
        in
        let run_token hash created_by =
          Store.create_run_token db ~name:hash ~agent_id:a.id ~vault_id:v.id
            ~token_hash:hash ~created_by ~expires_at:None
        in
        (* An owner who has not joined, and no maker at all. *)
        let* () =
          expect_error "session, not a member" is_forbidden
            (session "s1" (Some o.id))
        in
        let* () =
          expect_error "session, no maker" is_forbidden (session "s2" None)
        in
        let* () =
          expect_error "run token, not a member" is_forbidden
            (run_token "r1" (Some o.id))
        in
        let* () =
          expect_error "run token, no maker" is_forbidden (run_token "r2" None)
        in
        (* A proxy is enough. *)
        let* _ =
          ok "join"
            (Store.set_member db ~vault_id:v.id ~user_id:o.id ~role:Proxy
               ~created_by:(Some o.id))
        in
        let* _ = ok "session" (session "s3" (Some o.id)) in
        let+ _ = ok "run token" (run_token "r3" (Some o.id)) in
        ());
    test "leaving a vault revokes what one made there" (fun db ->
        let user email role =
          ok email
            (Store.create_user db ~email ~password_hash:"h" ~instance_role:role)
        in
        let* o = user "o@example.com" Owner in
        let* m = user "m@example.com" Member in
        let* v =
          ok "vault"
            (Store.create_vault db ~created_by:m.id ~name:"main" ~policy:Deny)
        in
        let* w =
          ok "other" (Store.create_vault db ~name:"other" ~policy:Deny)
        in
        let* role =
          ok "creator" (Store.vault_role db ~vault_id:v.id ~user_id:m.id)
        in
        Alcotest.(check bool)
          "the creator is its admin" true (role = Some Role.Admin);
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let* () =
          ok "grant other" (Store.grant db ~agent_id:a.id ~vault_id:w.id)
        in
        let* _ =
          ok "join other"
            (Store.set_member db ~vault_id:w.id ~user_id:m.id ~role:Member
               ~created_by:(Some o.id))
        in
        let* _ =
          ok "owner joins"
            (Store.set_member db ~vault_id:v.id ~user_id:o.id ~role:Admin
               ~created_by:(Some o.id))
        in
        let now = Ptime_clock.now () in
        let session hash vault_id created_by =
          ok "session"
            (Store.create_session db ~agent_id:a.id ~vault_id ~token_hash:hash
               ~created_by ~now ~expires_at:(at 60.))
        in
        let* _ = session "s1" v.id (Some m.id) in
        let* other_vault = session "s2" w.id (Some m.id) in
        let* by_owner = session "s3" v.id (Some o.id) in
        let* _ =
          ok "run token"
            (Store.create_run_token db ~name:"ci" ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"r1" ~created_by:(Some m.id) ~expires_at:None)
        in
        let* manages =
          ok "manages" (Store.manages_agent db ~user:m ~agent_id:a.id)
        in
        Alcotest.(check bool) "manages its agent" true manages;
        let* () =
          ok "leave" (Store.remove_member db ~vault_id:v.id ~user_id:m.id ~now)
        in
        let* active =
          ok "list" (Store.list_sessions db ~agent_id:a.id ~now ())
        in
        Alcotest.(check (list string))
          "left"
          (List.sort compare [ other_vault.id; by_owner.id ])
          (List.sort compare
             (List.map (fun (s : Store.session) -> s.id) active));
        let* tokens = ok "tokens" (Store.list_run_tokens db ()) in
        Alcotest.(check int) "the run token is gone" 0 (List.length tokens);
        let* manages =
          ok "manages" (Store.manages_agent db ~user:m ~agent_id:a.id)
        in
        Alcotest.(check bool) "no longer" false manages;
        let* manages =
          ok "an owner" (Store.manages_agent db ~user:o ~agent_id:a.id)
        in
        Alcotest.(check bool) "an owner manages any agent" true manages;
        let* () =
          expect_error "not a member" is_not_found
            (Store.remove_member db ~vault_id:v.id ~user_id:m.id ~now)
        in
        let* () =
          expect_error "unknown user" is_not_found
            (Store.set_member db ~vault_id:v.id ~user_id:"nope" ~role:Admin
               ~created_by:None)
        in
        let* () = ok "delete" (Store.delete_user db m.id) in
        let+ active =
          ok "list" (Store.list_sessions db ~agent_id:a.id ~now ())
        in
        Alcotest.(check (list string))
          "deleting the user revokes the rest" [ by_owner.id ]
          (List.map (fun (s : Store.session) -> s.id) active));
    test "the last owner keeps the role" (fun db ->
        let user email role =
          ok email
            (Store.create_user db ~email ~password_hash:"h" ~instance_role:role)
        in
        let* a = user "a@example.com" Owner in
        let* b = user "b@example.com" Member in
        let* () =
          expect_error "demote the last owner" is_conflict
            (Store.set_instance_role db a.id Member)
        in
        let* () =
          expect_error "delete the last owner" is_conflict
            (Store.delete_user db a.id)
        in
        let* b = ok "promote" (Store.set_instance_role db b.id Owner) in
        Alcotest.(check bool) "promoted" true (b.instance_role = Role.Owner);
        let* a = ok "demote" (Store.set_instance_role db a.id No_access) in
        let* got = ok "get" (Store.get_user db a.id) in
        Alcotest.(check bool) "demoted" true (got.instance_role = Role.No_access);
        Alcotest.(check bool)
          "returned" true
          (a.instance_role = got.instance_role);
        let* () = ok "delete a" (Store.delete_user db a.id) in
        expect_error "unknown user" is_not_found
          (Store.set_instance_role db "nobody" Owner));
    test "a vault's creator is its admin" (fun db ->
        let* a =
          ok "a"
            (Store.create_user db ~email:"a@example.com" ~password_hash:"h"
               ~instance_role:Member)
        in
        let* b =
          ok "b"
            (Store.create_user db ~email:"b@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* _ =
          ok "mine"
            (Store.create_vault db ~created_by:a.id ~name:"mine" ~policy:Deny)
        in
        let* _ =
          ok "plain" (Store.create_vault db ~name:"plain" ~policy:Deny)
        in
        let names l = List.map (fun (v : Store.vault) -> v.name) l in
        let* of_a = ok "of a" (Store.list_vaults ~member:a.id db) in
        let* of_b = ok "of b" (Store.list_vaults ~member:b.id db) in
        let+ all = ok "all" (Store.list_vaults db) in
        Alcotest.(check (list string)) "a" [ "mine" ] (names of_a);
        Alcotest.(check (list string)) "b" [] (names of_b);
        Alcotest.(check (list string)) "all" [ "mine"; "plain" ] (names all));
  ]

(* Inits run at once each write the key if there is none: one wins. *)
let master_key =
  let key i : Store.master_key =
    {
      kdf = "scrypt";
      kdf_params = "p";
      salt = "salt";
      wrapped_dek = Printf.sprintf "key %d" i;
    }
  in
  [
    test "a master password replaces the one it was checked against" (fun db ->
        let key n =
          {
            Store.kdf = "scrypt";
            wrapped_dek = "dek " ^ n;
            kdf_params = "params";
            salt = "salt " ^ n;
          }
        in
        let* first = ok "first" (Store.create_master_key db (key "1")) in
        Alcotest.(check bool) "first" true first;
        let* second =
          ok "second" (Store.replace_master_key db ~old:(key "1") (key "2"))
        in
        Alcotest.(check bool) "second" true second;
        let* third =
          ok "third" (Store.replace_master_key db ~old:(key "1") (key "3"))
        in
        Alcotest.(check bool) "third" false third;
        let+ k = ok "key" (Store.get_master_key db) in
        Alcotest.(check bool) "the second" true (k = Some (key "2")));
    test "one of the keys written at once is kept" (fun db ->
        let one i =
          Test_db.with_second_store db (fun s ->
              ok "create" (Store.create_master_key s (key i)))
        in
        let* created = Lwt.all (List.map one [ 0; 1; 2; 3 ]) in
        Alcotest.(check int)
          "one written" 1
          (List.length (List.filter Fun.id created));
        let winner =
          let rec find i = function
            | true :: _ -> i
            | _ :: l -> find (i + 1) l
            | [] -> assert false
          in
          find 0 created
        in
        let* set =
          ok "audit"
            (Store.list_audit db
               {
                 Store.audit_filter with
                 audit_action = Some "master_password.set";
               })
        in
        Alcotest.(check int) "one recorded" 1 (List.length set);
        let* m = ok "get" (Store.get_master_key db) in
        Alcotest.(check (option string))
          "the winner's key"
          (Some (Printf.sprintf "key %d" winner))
          (Option.map (fun (m : Store.master_key) -> m.wrapped_dek) m);
        let* () = ok "change" (Store.set_master_key db (key 9)) in
        let+ m = ok "get" (Store.get_master_key db) in
        Alcotest.(check (option string))
          "replaced" (Some "key 9")
          (Option.map (fun (m : Store.master_key) -> m.wrapped_dek) m));
  ]

(* On PostgreSQL: the tables and columns are those of SQLite. *)
let same_schema =
  match Test_db.postgres with
  | None -> []
  | Some _ ->
      let columns url sql =
        let* c = Caqti_lwt_unix.connect url in
        match c with
        | Error e -> Alcotest.fail (Caqti_error.show e)
        | Ok (module C : Caqti_lwt.CONNECTION) -> (
            let* r =
              C.collect_list
                Caqti_request.Infix.(
                  Caqti_type.(unit ->* t2 string string) ~oneshot:true sql)
                ()
            in
            let+ () = C.disconnect () in
            match r with
            | Ok l -> List.sort compare l
            | Error e -> Alcotest.fail (Caqti_error.show e))
      in
      [
        test "PostgreSQL has the tables and columns of SQLite" (fun _ ->
            let* pg =
              columns
                (Option.get (Test_db.current_url ()))
                "SELECT table_name::text, column_name::text FROM \
                 information_schema.columns WHERE table_schema = \
                 current_schema()"
            in
            with_file (fun _ path ->
                let+ sqlite =
                  columns
                    (Uri.make ~scheme:"sqlite3" ~path ())
                    "SELECT m.name, p.name FROM sqlite_master m, \
                     pragma_table_info(m.name) p WHERE m.type = 'table' AND \
                     m.name <> 'sqlite_sequence'"
                in
                Alcotest.(check (list (pair string string))) "columns" sqlite pg));
      ]

let oidc_flows =
  let put db ?(now = Ptime_clock.now ()) ?(max_flows = 3) key =
    ok "put"
      (Store.put_oidc_flow db ~key_hash:key ~ciphertext:("c" ^ key)
         ~expires_at:(Option.get (Ptime.add_span now (span 600.)))
         ~now ~max_flows)
  in
  let take db key = ok "take" (Store.take_oidc_flow db ~key_hash:key) in
  [
    test "a waiting login is taken once" (fun db ->
        let* () = put db "a" in
        let* r = take db "a" in
        Alcotest.(check (option string)) "taken" (Some "ca") r;
        let+ r = take db "a" in
        Alcotest.(check (option string)) "gone" None r);
    test "expired and oldest logins make room" (fun db ->
        let* () = put db ~now:(at (-700.)) "expired" in
        let* () = put db ~now:(at (-3.)) "a" in
        let* () = put db ~now:(at (-2.)) "b" in
        let* () = put db ~now:(at (-1.)) "c" in
        let* () = put db "d" in
        let* got = Lwt_list.map_s (take db) [ "expired"; "a"; "b"; "c"; "d" ] in
        Alcotest.(check (list (option string)))
          "left"
          [ None; None; Some "cb"; Some "cc"; Some "cd" ]
          got;
        Lwt.return_unit);
    test "of two servers, one takes a login" (fun db ->
        Test_db.with_second_store db @@ fun other ->
        let keys = List.init 20 string_of_int in
        let* () = Lwt_list.iter_s (put db ~max_flows:100) keys in
        let+ got =
          Lwt_list.map_p (fun k -> Lwt.both (take db k) (take other k)) keys
        in
        List.iter
          (fun (a, b) ->
            Alcotest.(check int)
              "once" 1
              (List.length (List.filter Option.is_some [ a; b ])))
          got);
  ]
  @
  match Test_db.postgres with
  | None -> []
  | Some _ ->
      [
        (* /oidc/login is not authenticated: it must not wait for, nor take,
           the lock that the servers' writes share. *)
        test "a login is kept while another server writes" (fun db ->
            Test_db.with_second_store db @@ fun other ->
            let locked, lock = Lwt.wait () in
            let released, release = Lwt.wait () in
            let holder =
              Store.in_transaction other (fun _ ->
                  Lwt.wakeup lock ();
                  Lwt.map Result.ok released)
            in
            let* () = locked in
            let* r =
              Lwt.pick
                [
                  Lwt.map (fun () -> `Kept) (put db "a");
                  Lwt.map (fun () -> `Waited) (Lwt_unix.sleep 5.);
                ]
            in
            Lwt.wakeup release ();
            let* () = ok "holder" holder in
            Alcotest.(check bool) "kept without waiting" true (r = `Kept);
            let+ got = take db "a" in
            Alcotest.(check (option string)) "taken" (Some "ca") got);
      ]

(* keystile migrate-db *)

(* Runs SQL on a database of its own connection. *)
let on url f =
  let* c = Caqti_lwt_unix.connect url in
  match c with
  | Error e -> Alcotest.fail (Caqti_error.show e)
  | Ok (module C : Caqti_lwt.CONNECTION) ->
      Lwt.finalize (fun () -> f (module C : Caqti_lwt.CONNECTION)) C.disconnect

let caqti what p =
  let+ r = p in
  match r with
  | Ok x -> x
  | Error e -> Alcotest.failf "%s: %s" what (Caqti_error.show e)

let sqlite_url path = Uri.make ~scheme:"sqlite3" ~path ()

(* Every row of every table that migrate-db copies, sorted. *)
let all_rows url =
  on url (fun (module C) ->
      Lwt_list.map_s
        (fun (t : Copy.table) ->
          let+ rows =
            caqti t.name
              (C.collect_list
                 Caqti_request.Infix.(
                   (Caqti_type.unit ->* Copy.row t)
                     ~oneshot:true (Copy.select t))
                 ())
          in
          (t.name, List.sort compare rows))
        Copy.tables)

(* A row in every table, through the store. *)
let fill db =
  let key = "key-material" in
  let* () =
    ok "master key"
      (Store.set_master_key db
         {
           kdf = "scrypt";
           kdf_params = "{}";
           salt = "\000salt\255";
           wrapped_dek = "\001\002\000";
         })
  in
  let* () =
    ok "ca" (Store.set_ca db { cert_pem = "PEM"; key_ciphertext = "\000ca" })
  in
  let* () = ok "setting" (Store.set_setting db "log_retention_days" "3") in
  let* u =
    ok "user"
      (Store.create_user db ~email:"Owner@x.test" ~password_hash:"h"
         ~instance_role:Owner)
  in
  let* () =
    ok "ui session"
      (Store.create_ui_session db ~user_id:u.id ~token_hash:"ui"
         ~expires_at:(at 60.))
  in
  let* _ =
    ok "api token"
      (Store.create_api_token db ~user_id:u.id ~name:"ci" ~token_hash:"api"
         ~expires_at:None)
  in
  let* _ =
    ok "identity"
      (Store.link_identity db ~user_id:u.id ~issuer:"https://idp" ~subject:"s"
         ~email:None)
  in
  let* _ =
    ok "link url"
      (Store.create_link_url db ~user_id:u.id ~token_hash:"link"
         ~created_by:u.id ~expires_at:(at 60.))
  in
  let* () =
    ok "oidc flow"
      (Store.put_oidc_flow db ~key_hash:"flow" ~ciphertext:"\000sealed"
         ~expires_at:(at 600.) ~now:(Ptime_clock.now ()) ~max_flows:10)
  in
  let* () =
    ok "oauth connect flow"
      (Store.put_oauth_connect_flow db ~user_id:u.id ~key_hash:"connect"
         ~ciphertext:"\000sealed" ~expires_at:(at 600.)
         ~now:(Ptime_clock.now ()) ~max_flows_per_user:10 ~max_flows:10)
  in
  let* v =
    ok "vault"
      (Store.create_vault db ~created_by:u.id ~name:"main" ~policy:Deny)
  in
  let* () =
    ok "credential"
      (Store.set_credential db ~vault_id:v.id ~key:"TOKEN"
         ~ciphertext:("\000sealed" ^ key))
  in
  (* OAuth credentials: one with a secret, one without, and one that was
     OAuth and is static again. *)
  let* () =
    ok "oauth"
      (Store.set_oauth_credential db ~vault_id:v.id ~key:"OAUTH"
         ~ciphertext:"\000access" ~client:oauth_client
         ~secrets:{ client_secret = Some "\000secret"; refresh_token = "\000r" }
         ~expires_at:(Some (at 3600.)))
  in
  let* () =
    ok "public oauth"
      (Store.set_oauth_credential db ~vault_id:v.id ~key:"PUBLIC"
         ~ciphertext:"\000access"
         ~client:{ oauth_client with token_auth = `None; scopes = None }
         ~secrets:{ client_secret = None; refresh_token = "\000r" }
         ~expires_at:None)
  in
  let* () =
    ok "static again"
      (Store.set_credential db ~vault_id:v.id ~key:"PUBLIC"
         ~ciphertext:"\000plain")
  in
  let* () =
    ok "oauth again"
      (Store.set_oauth_credential db ~vault_id:v.id ~key:"PUBLIC"
         ~ciphertext:"\000access"
         ~client:{ oauth_client with token_auth = `None; scopes = None }
         ~secrets:{ client_secret = None; refresh_token = "\000r" }
         ~expires_at:None)
  in
  let* _ =
    ok "service"
      (Store.create_service db ~vault_id:v.id
         (service ~enabled:false "api" (Bearer { token = "TOKEN" })))
  in
  let* a = ok "agent" (Store.create_agent db ~name:"bot" ~description:"d") in
  let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
  let* rt =
    ok "run token"
      (Store.create_run_token db ~name:"run" ~agent_id:a.id ~vault_id:v.id
         ~token_hash:"run" ~created_by:(Some u.id) ~expires_at:None)
  in
  let* s =
    ok "session"
      (Store.create_session db ~run_token_id:rt.id ~label:"job" ~agent_id:a.id
         ~vault_id:v.id ~token_hash:"sess" ~created_by:(Some u.id)
         ~now:(Ptime_clock.now ()) ~expires_at:(at 60.))
  in
  let entry : Store.log_entry =
    {
      log_id = 0;
      time = Ptime_clock.now ();
      vault_id = v.id;
      agent_name = "bot";
      session_id = Some s.id;
      session_label = Some "job";
      meth = "GET";
      scheme = "https";
      host = "api.example.com";
      port = 443;
      path = "/x";
      service_name = Some "api";
      decision = "injected";
      credential_keys = [ "TOKEN" ];
      status = 200;
      upstream_status = Some 200;
      error = None;
      duration_ms = 3;
      request_bytes = 4_000_000_000;
      response_bytes = 5;
      agent_token_id = None;
      agent_token_name = None;
    }
  in
  let* () = ok "log" (Store.insert_log db entry) in
  let* () = ok "log" (Store.insert_log db entry) in
  Lwt.return v

(* The database to copy into, and its URL: the test's PostgreSQL schema, or
   another SQLite file. *)
let with_target f =
  match Test_db.postgres with
  | Some _ ->
      Test_db.with_store (fun db -> f db (Option.get (Test_db.current_url ())))
  | None -> with_file (fun db path -> f db (sqlite_url path))

let copying =
  [
    test_file "the copy list has every table and column" (fun _ path ->
        let kind (t : Copy.table) c =
          match List.assoc_opt c t.columns with
          | Some (Text | Text_opt) -> "TEXT"
          | Some (Int | Int_opt | Bool) -> "INTEGER"
          | Some (Bytes | Bytes_opt) -> "BLOB"
          | None -> "missing"
        in
        let nullable (t : Copy.table) c =
          match List.assoc_opt c t.columns with
          | Some (Text_opt | Int_opt | Bytes_opt) -> 1
          | _ -> 0
        in
        let* schema =
          on (sqlite_url path) (fun (module C) ->
              caqti "columns"
                (C.collect_list
                   Caqti_request.Infix.(
                     Caqti_type.(unit ->* t4 string string string int)
                       ~oneshot:true
                       "SELECT m.name, p.name, p.type, p.\"notnull\" = 0 AND \
                        p.pk = 0 FROM sqlite_master m, \
                        pragma_table_info(m.name) p WHERE m.type = 'table' AND \
                        m.name NOT IN ('sqlite_sequence', 'schema_version')")
                   ()))
        in
        let listed =
          List.concat_map
            (fun (t : Copy.table) ->
              List.map
                (fun (c, _) -> (t.name, c, kind t c, nullable t c))
                t.columns)
            Copy.tables
        in
        let sort = List.sort compare in
        Alcotest.(check (list (pair (pair string string) (pair string int))))
          "same"
          (List.map (fun (t, c, k, n) -> ((t, c), (k, n))) (sort schema))
          (List.map (fun (t, c, k, n) -> ((t, c), (k, n))) (sort listed));
        Lwt.return_unit);
    test_file "copies every row as it is" (fun source path ->
        let* v = fill source in
        let* counts = ok "counts" (Store.row_counts source) in
        let* ro = ok "read-only" (Store.open_read_only path) in
        let* before = all_rows (sqlite_url path) in
        with_target (fun target url ->
            (* The target's connections are those of the server, at READ
               COMMITTED whatever the server's default (REPEATABLE READ in
               checks.postgres). *)
            let* () =
              match Test_db.postgres with
              | None -> Lwt.return_unit
              | Some _ ->
                  let+ level =
                    ok "isolation"
                      (Store.in_transaction target
                         (fun (module C : Caqti_lwt.CONNECTION) ->
                           C.find
                             Caqti_request.Infix.(
                               (Caqti_type.unit ->! Caqti_type.string)
                                 "SHOW default_transaction_isolation")
                             ()))
                  in
                  Alcotest.(check string) "isolation" "read committed" level
            in
            let* copied = ok "copy" (Store.copy_into ~from:ro ~into:target) in
            let* () = Store.close ro in
            Alcotest.(check (list (pair string int))) "counts" counts copied;
            Alcotest.(check int)
              "request logs" 2
              (List.assoc "request_logs" copied);
            let* after = all_rows url in
            Alcotest.(check bool) "same rows" true (before = after);
            let* () =
              expect_error "again" is_conflict
                (Store.copy_into ~from:source ~into:target)
            in
            (* The next log gets a new id. *)
            let* logs =
              ok "logs"
                (Store.list_logs target ~vault_id:v.id Store.default_filter)
            in
            let* () =
              ok "log"
                (Store.insert_log target { (List.hd logs) with log_id = 0 })
            in
            let+ logs =
              ok "logs"
                (Store.list_logs target ~vault_id:v.id Store.default_filter)
            in
            Alcotest.(check (list int))
              "ids" [ 3; 2; 1 ]
              (List.map (fun (l : Store.log_entry) -> l.log_id) logs)));
    (* Rows written before the request log kept only UTF-8: PostgreSQL
       refuses them, so they are copied as insert_log writes them now. *)
    test_file "log text that is not UTF-8 is copied as %XX" (fun source path ->
        let* v = fill source in
        let* () =
          on (sqlite_url path) (fun (module C) ->
              caqti "bad bytes"
                (C.exec
                   Caqti_request.Infix.(
                     (Caqti_type.unit ->. Caqti_type.unit)
                       ~oneshot:true
                       "UPDATE request_logs SET path = CAST(X'2F78FF' AS \
                        TEXT), host = CAST(X'6800' AS TEXT) WHERE id = 1")
                   ()))
        in
        with_target (fun target _ ->
            let* _ = ok "copy" (Store.copy_into ~from:source ~into:target) in
            let+ logs =
              ok "logs"
                (Store.list_logs target ~vault_id:v.id Store.default_filter)
            in
            Alcotest.(check (list (pair string string)))
              "paths and hosts"
              [ ("/x", "api.example.com"); ("/x%FF", "h%00") ]
              (List.map (fun (l : Store.log_entry) -> (l.path, l.host)) logs)));
    (* A row that the target refuses (a grant of a vault that is not there,
       which SQLite let in with its foreign keys off) stops the copy: the
       target is left empty, at its version. *)
    test_file "a copy that fails leaves the target empty" (fun source path ->
        let* _ = fill source in
        let* () =
          on (sqlite_url path) (fun (module C) ->
              let exec sql =
                caqti sql
                  (C.exec
                     Caqti_request.Infix.(
                       (Caqti_type.unit ->. Caqti_type.unit) ~oneshot:true sql)
                     ())
              in
              let* () = exec "PRAGMA foreign_keys = OFF" in
              exec
                "INSERT INTO agent_vaults (agent_id, vault_id, created_at) \
                 SELECT id, 'no-such-vault', created_at FROM agents")
        in
        with_target (fun target _ ->
            let* _ =
              expect_error "copy"
                (fun _ -> true)
                (Store.copy_into ~from:source ~into:target)
            in
            let* counts = ok "counts" (Store.row_counts target) in
            List.iter (fun (t, n) -> Alcotest.(check int) t 0 n) counts;
            let+ version = ok "version" (Store.schema_version target) in
            Alcotest.(check int) "version" Store.latest_schema_version version));
    test_file "an older schema is not copied" (fun source path ->
        let* () =
          on (sqlite_url path) (fun (module C) ->
              caqti "downgrade"
                (C.exec
                   Caqti_request.Infix.(
                     (Caqti_type.unit ->. Caqti_type.unit)
                       ~oneshot:true "UPDATE schema_version SET version = 6")
                   ()))
        in
        let* () = expect_error "counts" is_invalid (Store.row_counts source) in
        with_target (fun target _ ->
            expect_error "copy" is_invalid
              (Store.copy_into ~from:source ~into:target)));
  ]

let audit =
  let alice =
    {
      Store.actor_kind = "user";
      actor_id = Some "u1";
      actor_label = "alice@example.com";
      auth_kind = "api_token";
      auth_id = Some "t1";
    }
  in
  let events db f = ok "list" (Store.list_audit db f) in
  [
    test "changing the policy and proposals at once records both" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* _ =
          ok "update"
            (Store.update_vault db ~vault_id:v.id ~policy:Passthrough
               ~proposals_enabled:false ())
        in
        let+ es =
          events db
            {
              Store.audit_filter with
              audit_vault_id = Some v.id;
              audit_action = Some "vault.update";
            }
        in
        match es with
        | [ e ] ->
            Alcotest.(check (list string))
              "keys"
              [ "proposals_enabled"; "unmatched_host_policy" ]
              (List.sort compare
                 (List.map fst (Yojson.Safe.Util.to_assoc e.event_changes)))
        | _ -> Alcotest.fail "one vault.update");
    test "OAuth credentials and their refreshes are recorded, without values"
      (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () =
          Store.as_actor ~access:Store.unchecked alice (fun () ->
              let* () =
                ok "static"
                  (Store.set_credential db ~vault_id:v.id ~key:"A"
                     ~ciphertext:"sealed-marker")
              in
              set_oauth ~refresh_token:"refresh-marker" db ~vault_id:v.id "A")
        in
        let* r = refresh_state db ~vault_id:v.id "A" in
        let* _ =
          ok "temporary"
            (Store.fail_refresh db ~credential_id:r.credential_id
               ~generation:r.generation ~error:"http_503" ~stop:false
               ~retry_at:None ~now:(at 0.))
        in
        let* r = refresh_state db ~vault_id:v.id "A" in
        let* _ =
          finish ~refresh_token:"refresh-marker-2" db r "access-marker"
        in
        let* r = refresh_state db ~vault_id:v.id "A" in
        let* _ =
          ok "stopped"
            (Store.fail_refresh db ~credential_id:r.credential_id
               ~generation:r.generation ~error:"invalid_grant" ~stop:true
               ~retry_at:None ~now:(at 0.))
        in
        let* () =
          Store.as_actor ~access:Store.unchecked alice (fun () ->
              ok "static again"
                (Store.set_credential db ~vault_id:v.id ~key:"A"
                   ~ciphertext:"sealed-marker"))
        in
        let+ es =
          events db { Store.audit_filter with audit_vault_id = Some v.id }
        in
        let row (e : Store.audit_event) =
          let changes =
            match (e.event_action, e.event_changes) with
            | "credential.refresh", `Assoc l ->
                (* The expiry is a time; its field is enough here. *)
                String.concat "," (List.map fst l)
            | _, j -> Yojson.Safe.to_string j
          in
          (e.event_action, (e.actor.actor_kind, changes))
        in
        Alcotest.(check (list (pair string (pair string string))))
          "newest first"
          [
            ( "credential.set",
              ( "user",
                {|{"key":"A","kind":{"from":"oauth","to":"static"},"value_set":true}|}
              ) );
            ( "credential.refresh_stop",
              ("system", {|{"key":"A","error":"invalid_grant"}|}) );
            ( "credential.refresh",
              ("system", "key,expires_at,refresh_token_rotated") );
            ( "credential.set",
              ( "user",
                {|{"key":"A","kind":{"from":"static","to":"oauth"},"token_url":"https://auth.example.com/token","client_id":"client-1","token_auth":"basic","scopes":"read write","client_secret_set":true,"refresh_token_set":true,"connected":false}|}
              ) );
            ("credential.set", ("user", {|{"key":"A","value_set":true}|}));
            ( "vault.create",
              ( "system",
                {|{"name":"main","unmatched_host_policy":"deny","proposals_enabled":true}|}
              ) );
          ]
          (List.map row es);
        List.iter
          (fun (e : Store.audit_event) ->
            let j = Yojson.Safe.to_string e.event_changes in
            Alcotest.(check bool) "no marker" false (contains ~sub:"marker" j);
            Alcotest.(check bool)
              "no secret" false
              (contains ~sub:{|"secret"|} j))
          es);
    test "hiding the refreshes keeps the stops" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let* () = set_oauth db ~vault_id:v.id "A" in
        let* r = refresh_state db ~vault_id:v.id "A" in
        let* _ = finish db r "access-1" in
        let* r = refresh_state db ~vault_id:v.id "A" in
        let* _ =
          ok "stopped"
            (Store.fail_refresh db ~credential_id:r.credential_id
               ~generation:r.generation ~error:"invalid_grant" ~stop:true
               ~retry_at:None ~now:(at 0.))
        in
        let actions f =
          let+ es = events db { f with Store.audit_vault_id = Some v.id } in
          List.map (fun (e : Store.audit_event) -> e.event_action) es
        in
        let* all = actions Store.audit_filter in
        let+ hidden =
          actions { Store.audit_filter with audit_hide_refresh = true }
        in
        Alcotest.(check (list string))
          "all"
          [
            "credential.refresh_stop";
            "credential.refresh";
            "credential.set";
            "vault.create";
          ]
          all;
        Alcotest.(check (list string))
          "hidden"
          [ "credential.refresh_stop"; "credential.set"; "vault.create" ]
          hidden);
    test "a write records itself, as its actor, or not at all" (fun db ->
        let* v =
          Store.as_actor ~access:Store.unchecked alice (fun () ->
              ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny))
        in
        let* () =
          Store.as_actor ~access:Store.unchecked alice (fun () ->
              expect_error "again" is_conflict
                (Store.create_vault db ~name:"main" ~policy:Deny))
        in
        let* () =
          ok "credential"
            (Store.set_credential db ~vault_id:v.id ~key:"TOKEN"
               ~ciphertext:"sealed-marker")
        in
        let* es = events db Store.audit_filter in
        Alcotest.(check (list string))
          "actions, newest first"
          [ "credential.set"; "vault.create" ]
          (List.map (fun (e : Store.audit_event) -> e.event_action) es);
        let c = List.nth es 0 and e = List.nth es 1 in
        Alcotest.(check string) "system" "system" c.actor.actor_kind;
        Alcotest.(check (option string)) "actor" (Some "u1") e.actor.actor_id;
        Alcotest.(check (option string)) "token" (Some "t1") e.actor.auth_id;
        Alcotest.(check (option string))
          "vault" (Some "main") e.event_vault_name;
        Alcotest.(check string)
          "no value" {|{"key":"TOKEN","value_set":true}|}
          (Yojson.Safe.to_string c.event_changes);
        let* by_actor =
          events db
            { Store.audit_filter with audit_actor = Some "alice@example.com" }
        in
        Alcotest.(check int) "by actor" 1 (List.length by_actor);
        let* by_vault =
          events db { Store.audit_filter with audit_vault_id = Some v.id }
        in
        Alcotest.(check int) "by vault" 2 (List.length by_vault);
        let* page =
          events db
            {
              Store.audit_filter with
              audit_before_id = Some c.event_id;
              audit_limit = 10;
            }
        in
        Alcotest.(check int) "before" 1 (List.length page);
        (* The record stays when the vault goes. *)
        let* () = ok "delete" (Store.delete_vault db ~vault_id:v.id) in
        let* after =
          events db { Store.audit_filter with audit_vault_id = Some v.id }
        in
        Alcotest.(check int) "kept" 3 (List.length after);
        let* () = ok "trim" (Store.trim_audit db ~older_than:(at 1.)) in
        let+ left = events db Store.audit_filter in
        Alcotest.(check int) "trimmed" 0 (List.length left));
    test "two servers write and trim the record at once" (fun db ->
        Test_db.with_second_store db @@ fun other ->
        let store i = if i mod 2 = 0 then db else other in
        let* () =
          Lwt_list.iter_p
            (fun i ->
              let+ _ =
                ok "vault"
                  (Store.create_vault (store i)
                     ~name:(Printf.sprintf "vault-%d" i)
                     ~policy:Deny)
              in
              ())
            (List.init 20 Fun.id)
        in
        let* es = events db { Store.audit_filter with audit_limit = 100 } in
        Alcotest.(check int) "every write recorded" 20 (List.length es);
        let* () =
          Lwt_list.iter_p
            (fun i ->
              ok "trim" (Store.trim_audit (store i) ~older_than:(at 1.)))
            (List.init 6 Fun.id)
        in
        let+ left = events db Store.audit_filter in
        Alcotest.(check int) "trimmed" 0 (List.length left));
    test "a write whose record fails is undone" (fun db ->
        (* A trigger makes every insert into the record fail. *)
        let ddl =
          match Test_db.postgres with
          | None ->
              [
                {|CREATE TRIGGER refuse BEFORE INSERT ON audit_events
                  BEGIN SELECT RAISE(ABORT, 'refused'); END|};
              ]
          | Some _ ->
              [
                {|CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql
                  AS 'BEGIN RAISE EXCEPTION ''refused''; END'|};
                {|CREATE TRIGGER refuse BEFORE INSERT ON audit_events
                  FOR EACH ROW EXECUTE FUNCTION refuse()|};
              ]
        in
        let* () =
          Lwt_list.iter_s
            (fun sql ->
              ok "trigger"
                (Store.in_transaction db
                   (fun (module C : Caqti_lwt.CONNECTION) ->
                     C.exec
                       Caqti_request.Infix.(
                         (Caqti_type.unit ->. Caqti_type.unit) sql)
                       ())))
            ddl
        in
        let* r =
          Store.as_actor ~access:Store.unchecked alice (fun () ->
              Store.create_vault db ~name:"main" ~policy:Deny)
        in
        Alcotest.(check bool) "refused" true (Result.is_error r);
        let+ vs = ok "vaults" (Store.list_vaults db) in
        Alcotest.(check int) "no vault" 0 (List.length vs));
    test "an owner joining is recorded apart from adding a member" (fun db ->
        let* o =
          ok "owner"
            (Store.create_user db ~email:"o@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* m =
          ok "member"
            (Store.create_user db ~email:"m@example.com" ~password_hash:"h"
               ~instance_role:Member)
        in
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let as_owner f =
          Store.as_actor ~access:Store.unchecked
            {
              Store.actor_kind = "user";
              actor_id = Some o.id;
              actor_label = o.email;
              auth_kind = "ui_session";
              auth_id = None;
            }
            f
        in
        let* _ =
          as_owner (fun () ->
              ok "join"
                (Store.set_member db ~vault_id:v.id ~user_id:o.id ~role:Admin
                   ~created_by:(Some o.id)))
        in
        let* _ =
          as_owner (fun () ->
              ok "add"
                (Store.set_member db ~vault_id:v.id ~user_id:m.id ~role:Proxy
                   ~created_by:(Some o.id)))
        in
        let* _ =
          as_owner (fun () ->
              ok "promote"
                (Store.set_member db ~vault_id:v.id ~user_id:m.id ~role:Member
                   ~created_by:(Some o.id)))
        in
        let+ es =
          events db { Store.audit_filter with audit_vault_id = Some v.id }
        in
        Alcotest.(check (list (pair string string)))
          "actions"
          [
            ("member.role", {|{"role":{"from":"proxy","to":"member"}}|});
            ("member.add", {|{"role":"proxy"}|});
            ("vault.join", {|{"role":"admin"}|});
            ( "vault.create",
              {|{"name":"main","unmatched_host_policy":"deny","proposals_enabled":true}|}
            );
          ]
          (List.map
             (fun (e : Store.audit_event) ->
               (e.event_action, Yojson.Safe.to_string e.event_changes))
             es));
    test "an owner who has not joined sees no proposal's content" (fun db ->
        let* o =
          ok "owner"
            (Store.create_user db ~email:"o@example.com" ~password_hash:"h"
               ~instance_role:Owner)
        in
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let* _ =
          ok "session"
            (Store.create_session db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"h1" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let* u =
          ok "find" (Store.find_usable_session db ~token_hash:"h1" ~now)
        in
        let slot =
          {
            Store.key = "EXAMPLE_KEY";
            description = None;
            obtain_url = None;
            obtain_instructions = None;
            oauth = None;
          }
        in
        let* p =
          ok "propose"
            (Store.create_proposal db ~session:(Option.get u) ~services:[]
               ~credentials:[ slot ] ~message:None ~now)
        in
        let* () =
          ok "reject"
            (Store.reject_proposal db ~vault_id:v.id p.id
               ~reason:(Some "not this one") ~now)
        in
        let* p2 =
          ok "propose again"
            (Store.create_proposal db ~session:(Option.get u) ~services:[]
               ~credentials:[ slot ] ~message:None ~now)
        in
        let* view =
          ok "view" (Store.view_proposal db ~vault_id:v.id p2.id ~now)
        in
        let* _ =
          ok "approve"
            (Store.approve_proposal db ~vault_id:v.id p2.id
               ~version:view.version
               ~values:[ ("EXAMPLE_KEY", "sealed") ]
               ~now)
        in
        (* The approval's rows, by their proposal: the action and the
           proposal's ID, sorted. *)
        let approval () =
          let+ es =
            events db { Store.audit_filter with audit_viewer = Some o.id }
          in
          List.sort compare
            (List.filter_map
               (fun (e : Store.audit_event) ->
                 if
                   List.mem e.event_action
                     [ "proposal.approve"; "credential.set" ]
                 then Some (e.event_action, e.proposal_id)
                 else None)
               es)
        in
        let rows () =
          let+ es =
            events db { Store.audit_filter with audit_viewer = Some o.id }
          in
          List.filter_map
            (fun (e : Store.audit_event) ->
              if String.starts_with ~prefix:"proposal." e.event_action then
                Some
                  ( e.event_action,
                    ( Option.is_some e.event_target_name,
                      (e.event_target_id, Yojson.Safe.to_string e.event_changes)
                    ) )
              else None)
            es
        in
        let* hidden = rows () in
        Alcotest.(
          check (list (pair string (pair bool (pair (option string) string)))))
          "hidden"
          [
            ("proposal.approve", (false, (None, "null")));
            ("proposal.create", (false, (None, "null")));
            ("proposal.reject", (false, (None, "null")));
            ("proposal.create", (false, (None, "null")));
          ]
          hidden;
        let* hidden = approval () in
        Alcotest.(check (list (pair string (option string))))
          "no proposal_id"
          [ ("credential.set", None); ("proposal.approve", None) ]
          hidden;
        let* () = ok "delete" (Store.delete_vault db ~vault_id:v.id) in
        let* shown = approval () in
        Alcotest.(check (list (pair string (option string))))
          "the proposal_id once the vault is deleted"
          [ ("credential.set", Some p2.id); ("proposal.approve", Some p2.id) ]
          shown;
        let+ shown = rows () in
        Alcotest.(check (list (pair string (option string))))
          "shown once the vault is deleted"
          [
            ("proposal.approve", Some p2.id);
            ("proposal.create", Some p2.id);
            ("proposal.reject", Some p.id);
            ("proposal.create", Some p.id);
          ]
          (List.map (fun (a, (_, (t, _))) -> (a, t)) shown);
        List.iter
          (fun (a, (_, (_, c))) ->
            Alcotest.(check bool) (a ^ ": changes") true (c <> "null"))
          shown);
  ]

let connect_flows =
  [
    test "an OAuth credential keeps where it was connected" (fun db ->
        let* v = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
        let url = "https://auth.example.com/authorize?access_type=offline" in
        let* () =
          ok "connected"
            (Store.set_oauth_credential ~authorize_url:url db ~vault_id:v.id
               ~key:"A" ~ciphertext:"access-0" ~client:oauth_client
               ~secrets:{ client_secret = None; refresh_token = "r" }
               ~expires_at:None)
        in
        let url_of () =
          let+ l = ok "list" (Store.list_credentials db ~vault_id:v.id) in
          (Option.get (List.hd l).oauth).authorize_url
        in
        let* u = url_of () in
        Alcotest.(check (option string)) "kept" (Some url) u;
        (* Pasted again, it was not connected. *)
        let* () = set_oauth db ~vault_id:v.id "A" in
        let+ u = url_of () in
        Alcotest.(check (option string)) "pasted" None u);
    test "a connection is taken once, before it expires" (fun db ->
        let put ?(now = at 0.) ?(max_flows = 10) key_hash expires_in =
          ok "put"
            (Store.put_oauth_connect_flow db ~user_id:key_hash ~key_hash
               ~ciphertext:("sealed " ^ key_hash) ~expires_at:(at expires_in)
               ~now ~max_flows_per_user:10 ~max_flows)
        in
        let take ?(now = at 0.) key_hash =
          ok "take" (Store.take_oauth_connect_flow db ~key_hash ~now)
        in
        let opt = Alcotest.(option string) in
        let* () = put "a" 600. in
        let* () = put "b" 600. in
        let* () = put "c" 1. in
        let* x, y = Lwt.both (take "a") (take "a") in
        Alcotest.(check (list (option string)))
          "one of two" [ None; Some "sealed a" ]
          (List.sort compare [ x; y ]);
        let* r = take ~now:(at 2.) "c" in
        Alcotest.check opt "expired" None r;
        let* r = take "c" in
        Alcotest.check opt "gone with the take" None r;
        (* A full table drops the oldest; a put drops the expired. *)
        let* () = put ~max_flows:1 "d" 900. in
        let* r = take "b" in
        Alcotest.check opt "dropped when full" None r;
        let* () = put "e" 10. in
        let* () = put ~now:(at 20.) "f" 600. in
        let* r = take "e" in
        Alcotest.check opt "expired dropped" None r;
        let* r = take "d" in
        Alcotest.check opt "kept" (Some "sealed d") r;
        let+ r = take "f" in
        Alcotest.check opt "new" (Some "sealed f") r);
    test "a user who starts too many connections loses only their oldest"
      (fun db ->
        let put user_id key_hash expires_in =
          ok "put"
            (Store.put_oauth_connect_flow db ~user_id ~key_hash
               ~ciphertext:("sealed " ^ key_hash) ~expires_at:(at expires_in)
               ~now:(at 0.) ~max_flows_per_user:10 ~max_flows:20_000)
        in
        let take key_hash =
          ok "take" (Store.take_oauth_connect_flow db ~key_hash ~now:(at 0.))
        in
        let opt = Alcotest.(option string) in
        let* () = put "b" "b0" 100. in
        let* () =
          Lwt_list.iter_s
            (fun i -> put "a" (Printf.sprintf "a%02d" i) (600. +. float i))
            (List.init 11 Fun.id)
        in
        let* r = take "a00" in
        Alcotest.check opt "A's oldest" None r;
        let* r = take "a01" in
        Alcotest.check opt "A's next" (Some "sealed a01") r;
        let* r = take "a10" in
        Alcotest.check opt "A's newest" (Some "sealed a10") r;
        let+ r = take "b0" in
        Alcotest.check opt "B's, older than all of A's" (Some "sealed b0") r);
  ]

(* Rows that an older version wrote: a path prefix it took from a stray %,
   such as /a/%2E%2E/ from /a/%2%45%2%45/, or a row that does not decode.
   They are written here with SQL, since this version refuses them. *)
let raw db sql =
  ok sql
    (Store.in_transaction db (fun (module C : Caqti_lwt.CONNECTION) ->
         C.exec
           (Caqti_request.Infix.(Caqti_type.(unit ->. unit)) ~oneshot:true sql)
           ()))

let problems db =
  let+ l = ok "problems" (Store.stored_problems db ~now:(Ptime_clock.now ())) in
  List.sort compare
    (List.map (fun (p : Store.stored_problem) -> (p.vault, p.what)) l)

let prefix_of (s : Store.service) =
  Option.value ~default:"" s.service.rule.path_prefix

let stored_rows =
  let none = Auth.No_auth in
  [
    test "a stored path prefix is read as requests are normalized" (fun db ->
        (* Rows as an older version wrote them: from /a/%2%45%2%45/ it
           stored /a/%2E%2E/, from /%7%41 it stored /%7A, and /x%zz as is.
           Each of the three is disabled, beside an enabled service for
           every path, which must not take their requests. *)
        let* v, _ = maker_vault db in
        let create s = ok "create" (Store.create_service db ~vault_id:v.id s) in
        let* _ = create (service "root" none ~path_prefix:"/") in
        let* _ =
          create (service "dots" none ~path_prefix:"/a/x/" ~enabled:false)
        in
        let* _ =
          create (service "upper" none ~path_prefix:"/b/" ~enabled:false)
        in
        let* _ =
          create (service "stray" none ~path_prefix:"/c/" ~enabled:false)
        in
        let set name prefix =
          raw db
            (Printf.sprintf
               "UPDATE services SET path_prefix = '%s' WHERE name = '%s'" prefix
               name)
        in
        let* () = set "dots" "/a/%2E%2E/" in
        let* () = set "upper" "/%7A" in
        let* () = set "stray" "/x%zz" in
        let* l = ok "list" (Store.list_services db ~vault_id:v.id) in
        Alcotest.(check (list (pair string string)))
          "normalized as requests are"
          [
            ("dots", "/a/../");
            ("root", "/");
            ("stray", "/x%zz");
            ("upper", "/z");
          ]
          (List.map
             (fun (s : Store.service) -> (s.service.name, prefix_of s))
             l);
        let* proxy = ok "proxy" (Store.proxy_services db ~vault_id:v.id) in
        let d path =
          match
            Decision.decide Deny proxy
              {
                Service.scheme = Https;
                host = "api.example.com";
                port = 443;
                path = Path.normalize path;
              }
          with
          | Use s -> "use " ^ s.name
          | Service_disabled s -> "disabled " ^ s.name
          | Invalid_path _ -> "400"
          | _ -> "other"
        in
        Alcotest.(check (list (pair string string)))
          "decisions"
          [
            ("/z/x", "disabled upper");
            ("/%7A/x", "disabled upper");
            ("/%7%41/x", "400");
            ("/a/%2E%2E/x", "400");
            ("/a/%2%45%2%45/x", "400");
            ("/x%zz/y", "400");
            ("/other", "use root");
          ]
          (List.map
             (fun p -> (p, d p))
             [
               "/z/x";
               "/%7A/x";
               "/%7%41/x";
               "/a/%2E%2E/x";
               "/a/%2%45%2%45/x";
               "/x%zz/y";
               "/other";
             ]);
        let+ found = problems db in
        Alcotest.(check (list (pair string string)))
          "doctor"
          [
            ("main", "service dots");
            ("main", "service stray");
            ("main", "service upper");
          ]
          found);
    test "a stored path prefix with ..; still loads" (fun db ->
        (* Older versions took /a/..;/ as a prefix; this one refuses it when
           written, but a vault that has one must still load. *)
        let* v, _ = maker_vault db in
        let create s = ok "create" (Store.create_service db ~vault_id:v.id s) in
        let* _ = create (service "root" none ~path_prefix:"/") in
        let* _ = create (service "params" none ~path_prefix:"/a/x/") in
        let* () =
          raw db
            "UPDATE services SET path_prefix = '/a/..;/' WHERE name = 'params'"
        in
        let* l = ok "list" (Store.list_services db ~vault_id:v.id) in
        Alcotest.(check (list (pair string string)))
          "read as stored"
          [ ("params", "/a/..;/"); ("root", "/") ]
          (List.map
             (fun (s : Store.service) -> (s.service.name, prefix_of s))
             l);
        let* proxy = ok "proxy" (Store.proxy_services db ~vault_id:v.id) in
        let d path =
          match
            Decision.decide Deny proxy
              {
                Service.scheme = Https;
                host = "api.example.com";
                port = 443;
                path = Path.normalize path;
              }
          with
          | Use s -> "use " ^ s.name
          | Service_disabled s -> "disabled " ^ s.name
          | Invalid_path _ -> "400"
          | _ -> "other"
        in
        Alcotest.(check (list (pair string string)))
          "decisions"
          [ ("/a/..;/x", "400"); ("/a/x", "use root"); ("/b", "use root") ]
          (List.map (fun p -> (p, d p)) [ "/a/..;/x"; "/a/x"; "/b" ]);
        let+ found = problems db in
        Alcotest.(check (list (pair string string)))
          "doctor"
          [ ("main", "service params") ]
          found);
    test "a service row that does not decode is left out" (fun db ->
        let* v, _ = maker_vault db in
        let create s = ok "create" (Store.create_service db ~vault_id:v.id s) in
        let* _ = create (service "root" none ~path_prefix:"/") in
        let* _ = create (service "admin" none ~path_prefix:"/admin/") in
        let* () =
          raw db "UPDATE services SET auth = 'not json' WHERE name = 'admin'"
        in
        let* l = ok "list" (Store.list_services db ~vault_id:v.id) in
        Alcotest.(check (list string))
          "listed" [ "root" ]
          (List.map (fun (s : Store.service) -> s.service.name) l);
        let* () =
          expect_error "get"
            (fun _ -> true)
            (Store.get_service db ~vault_id:v.id "admin")
        in
        (* The proxy matches a disabled stand-in: no fall back to root. *)
        let* proxy = ok "proxy" (Store.proxy_services db ~vault_id:v.id) in
        let d path =
          Decision.decide Deny proxy
            {
              Service.scheme = Https;
              host = "api.example.com";
              port = 443;
              path;
            }
        in
        Alcotest.(check (option string))
          "admin" (Some "admin")
          (match d "/admin/users" with
          | Service_disabled s -> Some s.name
          | _ -> None);
        Alcotest.(check (option string))
          "root" (Some "root")
          (match d "/other" with Use s -> Some s.name | _ -> None);
        let+ found = problems db in
        Alcotest.(check (list (pair string string)))
          "doctor"
          [ ("main", "service admin") ]
          found);
    test "a stored proposal is read as it is stored" (fun db ->
        let* v, maker = maker_vault db in
        let* a =
          ok "agent" (Store.create_agent db ~name:"bot" ~description:"")
        in
        let* () = ok "grant" (Store.grant db ~agent_id:a.id ~vault_id:v.id) in
        let now = Ptime_clock.now () in
        let* _ =
          ok "session"
            (Store.create_session db ~agent_id:a.id ~vault_id:v.id
               ~token_hash:"h1" ~created_by:(Some maker) ~now
               ~expires_at:(at 60.))
        in
        let* u =
          ok "find" (Store.find_usable_session db ~token_hash:"h1" ~now)
        in
        let propose () =
          ok "propose"
            (Store.create_proposal db ~session:(Option.get u)
               ~services:[ service "proposed" none ~path_prefix:"/p/" ]
               ~credentials:[] ~message:None ~now)
        in
        let* dots = propose () in
        let* broken = propose () in
        let* fine = propose () in
        let* () =
          raw db
            (Printf.sprintf
               "UPDATE proposals SET services = REPLACE(services, '\"/p/\"', \
                '\"/a/%%2E%%2E/\"') WHERE id = '%s'"
               dots.id)
        in
        let* () =
          raw db
            (Printf.sprintf
               "UPDATE proposals SET services = 'not json' WHERE id = '%s'"
               broken.id)
        in
        let* l = ok "list" (Store.list_proposals db ~vault_id:v.id ~now) in
        Alcotest.(check (list string))
          "listed"
          (List.sort compare [ dots.id; fine.id ])
          (List.sort compare (List.map (fun (p : Store.proposal) -> p.id) l));
        let* p = ok "get" (Store.get_proposal db ~vault_id:v.id dots.id ~now) in
        Alcotest.(check (list (option string)))
          "normalized" [ Some "/a/../" ]
          (List.map (fun (s : Service.t) -> s.rule.path_prefix) p.services);
        let* () =
          expect_error "get broken"
            (fun _ -> true)
            (Store.get_proposal db ~vault_id:v.id broken.id ~now)
        in
        let* found = problems db in
        Alcotest.(check (list (pair string string)))
          "doctor"
          (List.sort compare
             [
               ("main", "pending proposal " ^ dots.id ^ " (service proposed)");
               ("main", "proposal " ^ broken.id);
             ])
          found;
        (* Approving checks the service as one that a person sends. *)
        let* view =
          ok "view" (Store.view_proposal db ~vault_id:v.id dots.id ~now)
        in
        let* () =
          expect_error "approve" is_invalid
            (Store.approve_proposal db ~vault_id:v.id dots.id
               ~version:view.version ~values:[] ~now)
        in
        let* () =
          ok "reject"
            (Store.reject_proposal db ~vault_id:v.id dots.id ~reason:None ~now)
        in
        let+ found = problems db in
        Alcotest.(check (list (pair string string)))
          "after rejecting"
          [ ("main", "proposal " ^ broken.id) ]
          found);
  ]

(* Whom a change is made for, checked again when it is saved (ADR 052). *)

type world = {
  alice : Store.user;  (** An owner, and an admin of [vault]. *)
  vault : Store.vault;
  bot : Store.agent;  (** With access to [vault]. *)
  api_token : string;
  run_token : string;
  session : string;
  identity : string;
}

let world db =
  let user email =
    ok email
      (Store.create_user db ~email ~password_hash:"h1" ~instance_role:Owner)
  in
  let* alice = user "alice@example.com" in
  let* _ = user "owner@example.com" in
  let* vault = ok "vault" (Store.create_vault db ~name:"main" ~policy:Deny) in
  let* _ =
    ok "member"
      (Store.set_member db ~vault_id:vault.id ~user_id:alice.id ~role:Admin
         ~created_by:None)
  in
  let* bot = ok "agent" (Store.create_agent db ~name:"bot" ~description:"") in
  let* () = ok "grant" (Store.grant db ~agent_id:bot.id ~vault_id:vault.id) in
  let* t =
    ok "API token"
      (Store.create_api_token db ~user_id:alice.id ~name:"t" ~token_hash:"t1"
         ~expires_at:(Some (at 3600.)))
  in
  let* () =
    ok "UI session"
      (Store.create_ui_session db ~user_id:alice.id ~token_hash:"s1"
         ~expires_at:(at 3600.))
  in
  let* r =
    ok "run token"
      (Store.create_run_token db ~name:"ci" ~agent_id:bot.id ~vault_id:vault.id
         ~token_hash:"r1" ~created_by:(Some alice.id)
         ~expires_at:(Some (at 3600.)))
  in
  let* s =
    ok "session"
      (Store.create_session db ~agent_id:bot.id ~vault_id:vault.id
         ~token_hash:"p1" ~created_by:(Some alice.id) ~now:(at 0.)
         ~expires_at:(at 3600.))
  in
  let+ i =
    ok "identity"
      (Store.link_identity db ~user_id:alice.id ~issuer:"https://idp.test"
         ~subject:"alice" ~email:None)
  in
  {
    alice;
    vault;
    bot;
    api_token = t.id;
    run_token = r.id;
    session = s.id;
    identity = i.id;
  }

let tester =
  {
    Store.actor_kind = "user";
    actor_id = Some "u1";
    actor_label = "the tester";
    auth_kind = "api_token";
    auth_id = None;
  }

(* Makes the vault [name] with this access. *)
let write ?(now = fun () -> at 0.) ?(needs = []) db proof name =
  Lwt.catch
    (fun () ->
      Store.as_actor ~access:(Store.proven_by ~now proof) tester (fun () ->
          let create () =
            Lwt.map
              (fun _ -> None)
              (ok name (Store.create_vault db ~name ~policy:Deny))
          in
          List.fold_left
            (fun f need () -> Store.requiring need f)
            create needs ()))
    (function Store.Refused r -> Lwt.return_some r | e -> Lwt.reraise e)

let written db =
  let* vaults = ok "vaults" (Store.list_vaults db) in
  let+ events =
    ok "audit"
      (Store.list_audit db
         { Store.audit_filter with audit_actor = Some "the tester" })
  in
  ( List.filter_map
      (fun (v : Store.vault) -> if v.name = "main" then None else Some v.name)
      vaults
    |> List.sort compare,
    List.length events )

let names = Alcotest.(pair (list string) int)

(* A write goes through, and after [change] the same one is refused, for
   [refusal], and leaves nothing. *)
let refused_after ?now ?needs name proof refusal change =
  test name (fun db ->
      let* w = world db in
      let proof = proof w in
      let needs = match needs with Some f -> f w | None -> [] in
      let* r = write ~needs db proof "before" in
      Alcotest.(check bool) "before" true (r = None);
      let* () = change db w in
      let* r = write ?now ~needs db proof "after" in
      Alcotest.(check bool) "refused" true (r = Some (refusal w));
      let+ left = written db in
      Alcotest.check names "left" ([ "before" ], 1) left)

let kept_after ?(needs = fun _ -> []) name proof change =
  test name (fun db ->
      let* w = world db in
      let* () = change db w in
      let* r = write ~needs:(needs w) db (proof w) "after" in
      Alcotest.(check bool) "saved" true (r = None);
      let+ left = written db in
      Alcotest.check names "left" ([ "after" ], 1) left)

let set_role role db w =
  let+ _ = ok "role" (Store.set_instance_role db w.alice.id role) in
  ()

let set_vault_role role db w =
  let+ _ =
    ok "vault role"
      (Store.set_member db ~vault_id:w.vault.id ~user_id:w.alice.id ~role
         ~created_by:None)
  in
  ()

let leave db w =
  ok "leave"
    (Store.remove_member db ~vault_id:w.vault.id ~user_id:w.alice.id
       ~now:(at 0.))

let delete_alice db w = ok "delete" (Store.delete_user db w.alice.id)

let new_password ?keep_hash db w =
  let+ _ =
    ok "password" (Store.change_password db ~user_id:w.alice.id ~keep_hash "h2")
  in
  ()

(* Link URLs: alice made "first" and "second", which can be used, "used", which
   linked an identity to the other owner, and "expired". The other owner made
   "another's" for alice. *)
let link_urls db w =
  let* owner = ok "owner" (Store.find_user_by_email db "owner@example.com") in
  let owner = Option.get owner in
  let create ?(expires = 3600.) (maker : Store.user) (u : Store.user) hash =
    ok hash
      (Store.create_link_url db ~user_id:u.id ~token_hash:hash
         ~created_by:maker.id ~expires_at:(at expires))
  in
  let* used = create w.alice owner "used" in
  let* _ =
    ok "redeem"
      (Store.redeem_link_url db ~id:used.id ~now:(at 0.)
         ~issuer:"https://idp.test" ~subject:"owner" ~email:None)
  in
  let* _ = create ~expires:(-1.) w.alice owner "expired" in
  let* _ = create w.alice owner "first" in
  let* _ = create w.alice w.alice "second" in
  let+ _ = create owner w.alice "another's" in
  ()

let usable_link_urls db =
  Lwt_list.filter_s
    (fun hash ->
      let+ l = ok hash (Store.find_link_url db ~token_hash:hash ~now:(at 0.)) in
      l <> None)
    [ "first"; "second"; "another's" ]

(* The IDs of the API tokens, run tokens, sessions and agent tokens. *)
let tokens db w =
  let* api = ok "API" (Store.list_api_tokens db ~user_id:w.alice.id) in
  let* run = ok "run" (Store.list_run_tokens db ()) in
  let* sessions = ok "sessions" (Store.list_sessions db ~now:(at 0.) ()) in
  let+ agent = ok "agent" (Store.list_agent_tokens db ()) in
  [
    List.map (fun (k : Store.api_token) -> k.id) api;
    List.map (fun (k : Store.run_token) -> k.id) run;
    List.map (fun (s : Store.session) -> s.id) sessions;
    List.map (fun (k : Store.agent_token) -> k.id) agent;
  ]

let identities db =
  let+ l = ok "identities" (Store.list_identities db) in
  List.map (fun (i : Store.identity) -> i.id) l

(* The records of [actions]: the action, the target's name and the changes. *)
let recorded db actions =
  let+ events = ok "audit" (Store.list_audit db Store.audit_filter) in
  List.filter_map
    (fun (e : Store.audit_event) ->
      if List.mem e.event_action actions then
        Some
          (String.concat " "
             [
               e.event_action;
               Option.value ~default:"-" e.event_target_name;
               Yojson.Safe.to_string e.event_changes;
             ])
      else None)
    events
  |> List.sort compare

let exec_sql db sql =
  ok sql
    (Store.in_transaction db (fun (module C : Caqti_lwt.CONNECTION) ->
         C.exec
           Caqti_request.Infix.((Caqti_type.unit ->. Caqti_type.unit) sql)
           ()))

let rename_table db a b =
  exec_sql db (Printf.sprintf "ALTER TABLE %s RENAME TO %s" a b)

(* What [f] gives while the database refuses to delete a link URL. *)
let while_link_urls_are_held db f =
  let* () =
    exec_sql db "CREATE TABLE held (id TEXT REFERENCES identity_link_urls (id))"
  in
  let* () = exec_sql db "INSERT INTO held SELECT id FROM identity_link_urls" in
  let* r = f () in
  let+ () = exec_sql db "DROP TABLE held" in
  r

let access =
  let api_token w = Store.Api_token w.api_token in
  let ui_session _ = Store.Ui_session "s1" in
  let password w = Store.Password { user_id = w.alice.id; hash = "h1" } in
  let identity w =
    Store.Identity
      { user_id = w.alice.id; issuer = "https://idp.test"; subject = "alice" }
  in
  let run_token w = Store.Run_token w.run_token in
  let session w = Store.Session w.session in
  let gone ?now name proof change =
    refused_after ?now name proof (fun w -> No_proof (proof w)) change
  in
  let lacks name need change =
    refused_after name api_token
      ~needs:(fun w -> [ need w ])
      (fun w -> Lacks (need w))
      change
  in
  let owner _ = Store.Instance Owner in
  let admin w =
    Store.Vault { vault_id = w.vault.id; role = Admin; owners = false }
  in
  let admin_or_owner w =
    Store.Vault { vault_id = w.vault.id; role = Admin; owners = true }
  in
  let manages w = Store.Manages w.bot.id in
  let revokes_anyones w =
    Store.Revokes { vault_id = w.vault.id; created_by = None }
  in
  let revokes_own w =
    Store.Revokes { vault_id = w.vault.id; created_by = Some w.alice.id }
  in
  let revoke_grant db w =
    ok "revoke the grant"
      (Store.revoke_grant db ~agent_id:w.bot.id ~vault_id:w.vault.id
         ~now:(at 0.))
  in
  let nothing _ _ = Lwt.return_unit in
  let later () = at 7200. in
  let both db w =
    let* () = set_role Member db w in
    leave db w
  in
  (* A write sees what another server saved before it. *)
  let while_locked name sql expected =
    test name (fun db ->
        let* w = world db in
        let* r =
          Test_db.while_locked db
            (fun (module C : Caqti_lwt.CONNECTION) ->
              C.exec
                Caqti_request.Infix.(
                  (Caqti_type.string ->. Caqti_type.unit) sql)
                w.alice.id)
            (fun () ->
              write db (api_token w) ~needs:[ Store.Instance Owner ] "after")
        in
        Alcotest.(check bool) "the answer" true (r = expected w);
        let+ left = written db in
        Alcotest.check names "left"
          (if r = None then ([ "after" ], 1) else ([], 0))
          left)
  in
  [
    gone "API token: revoked" api_token (fun db w ->
        ok "revoke" (Store.delete_api_token db ~user_id:w.alice.id w.api_token));
    gone "API token: expired" ~now:later api_token nothing;
    gone "API token: the user deleted" api_token delete_alice;
    kept_after "API token: a new password keeps it" api_token new_password;
    gone "UI session: logged out" ui_session (fun db _ ->
        ok "log out" (Store.delete_ui_session db ~token_hash:"s1"));
    gone "UI session: expired" ~now:later ui_session nothing;
    gone "UI session: the user deleted" ui_session delete_alice;
    gone "UI session: a new password elsewhere" ui_session new_password;
    kept_after "UI session: a new password here" ui_session
      (new_password ~keep_hash:"s1");
    gone "password: changed" password new_password;
    gone "password: the user deleted" password delete_alice;
    kept_after "password: another role keeps it" password (set_role Member);
    gone "identity: unlinked" identity (fun db w ->
        ok "unlink" (Store.delete_identity db ~user_id:w.alice.id w.identity));
    gone "identity: the user deleted" identity delete_alice;
    gone "run token: deleted" run_token (fun db w ->
        ok "delete" (Store.delete_run_token db w.run_token ~now:(at 0.)));
    gone "run token: expired" ~now:later run_token nothing;
    gone "run token: its maker left the vault" run_token leave;
    gone "run token: the grant revoked" run_token revoke_grant;
    gone "session: revoked" session (fun db w ->
        ok "revoke" (Store.revoke_session db w.session ~now:(at 0.)));
    gone "session: expired" ~now:later session nothing;
    gone "session: the grant revoked" session revoke_grant;
    lacks "the owner role: a member now" owner (set_role Member);
    kept_after "the owner role: kept" api_token leave ~needs:(fun w ->
        [ owner w ]);
    lacks "a vault's admins: a member now" admin (set_vault_role Member);
    lacks "a vault's admins: left" admin leave;
    lacks "a vault's admins: the vault deleted" admin (fun db w ->
        ok "delete" (Store.delete_vault db ~vault_id:w.vault.id));
    kept_after "a vault's admins or owners: an owner who left" api_token leave
      ~needs:(fun w -> [ admin_or_owner w ]);
    lacks "a vault's admins or owners: neither" admin_or_owner both;
    kept_after "managing an agent: an owner" api_token leave ~needs:(fun w ->
        [ manages w ]);
    lacks "managing an agent: neither owner nor member" manages both;
    lacks "managing an agent: deleted" manages (fun db w ->
        ok "delete" (Store.delete_agent db ~agent_id:w.bot.id));
    lacks "revoking anyone's: a proxy now" revokes_anyones
      (set_vault_role Proxy);
    kept_after "revoking one's own: a proxy" api_token (set_vault_role Proxy)
      ~needs:(fun w -> [ revokes_own w ]);
    lacks "revoking one's own: left" revokes_own leave;
    test "a write needs all its proofs and roles" (fun db ->
        let* w = world db in
        let both () =
          Lwt.catch
            (fun () ->
              Store.as_actor
                ~access:(Store.proven_by ~now:(fun () -> at 0.) (ui_session w))
                tester
                (fun () ->
                  Store.proving (password w) (fun () ->
                      let+ _ =
                        ok "write"
                          (Store.create_agent db ~name:"another" ~description:"")
                      in
                      None)))
            (function
              | Store.Refused r -> Lwt.return_some r | e -> Lwt.reraise e)
        in
        let* () = new_password ~keep_hash:"s1" db w in
        let+ r = both () in
        Alcotest.(check bool) "refused" true (r = Some (No_proof (password w))));
    test "a new password deletes one's unused link URLs, and nothing else"
      (fun db ->
        let* w = world db in
        let* () = link_urls db w in
        let* _ =
          ok "agent token"
            (Store.create_agent_token db ~agent_id:w.bot.id ~name:"prod"
               ~token_hash:"a1" ~created_by:w.alice.id ~expires_at:None)
        in
        let rest () =
          let* tokens = tokens db w in
          let+ identities = identities db in
          tokens @ [ identities ]
        in
        let recorded () =
          recorded db [ "user.password"; "user.link_url_delete" ]
        in
        let change () =
          Store.change_password db ~user_id:w.alice.id ~keep_hash:None "h2"
        in
        let strings = Alcotest.(list string) in
        let nothing_changed what =
          let* l = usable_link_urls db in
          Alcotest.check strings (what ^ ": the URLs")
            [ "first"; "second"; "another's" ]
            l;
          let* l = recorded () in
          Alcotest.check strings (what ^ ": recorded") [] l;
          let+ u = ok "alice" (Store.get_user db w.alice.id) in
          Alcotest.(check string) (what ^ ": the password") "h1" u.password_hash
        in
        let* before = rest () in
        Alcotest.(check (list int))
          "one of each, and two identities" [ 1; 1; 1; 1; 2 ]
          (List.map List.length before);
        (* The password was changed by someone else meanwhile. *)
        let* r =
          Lwt_result.catch (fun () ->
              Store.as_actor
                ~access:
                  (Store.proven_by
                     ~now:(fun () -> at 0.)
                     (Password { user_id = w.alice.id; hash = "h0" }))
                tester change)
        in
        Alcotest.(check bool) "refused" true (Result.is_error r);
        let* () = nothing_changed "refused" in
        (* The database fails after the URLs were deleted. *)
        let* () = rename_table db "ui_sessions" "moved" in
        let* r = change () in
        Alcotest.(check bool) "failed" true (Result.is_error r);
        let* () = rename_table db "moved" "ui_sessions" in
        let* () = nothing_changed "failed" in
        let* () = rename_table db "identity_link_urls" "moved" in
        let* r = change () in
        Alcotest.(check bool) "not deleted" true (Result.is_error r);
        let* () = rename_table db "moved" "identity_link_urls" in
        let* () = nothing_changed "not deleted" in
        let* n = ok "change" (change ()) in
        Alcotest.(check int) "how many" 2 n;
        let* l = usable_link_urls db in
        Alcotest.check strings "left" [ "another's" ] l;
        let deleted =
          [
            {|user.link_url_delete alice@example.com {"reason":"user.password"}|};
            {|user.link_url_delete owner@example.com {"reason":"user.password"}|};
          ]
        and changed = "user.password alice@example.com {}" in
        let* l = recorded () in
        Alcotest.check strings "recorded" (deleted @ [ changed ]) l;
        let* after = rest () in
        Alcotest.(check (list strings)) "the rest" before after;
        let* n = ok "again" (change ()) in
        Alcotest.(check int) "none left" 0 n;
        let+ l = recorded () in
        Alcotest.check strings "no more recorded"
          (deleted @ [ changed; changed ])
          l);
    test "unlinking deletes the unused link URLs of the user, and no token"
      (fun db ->
        let* w = world db in
        let* () = link_urls db w in
        let* _ =
          ok "agent token"
            (Store.create_agent_token db ~agent_id:w.bot.id ~name:"prod"
               ~token_hash:"a1" ~created_by:w.alice.id ~expires_at:None)
        in
        let* second =
          ok "second identity"
            (Store.link_identity db ~user_id:w.alice.id
               ~issuer:"https://idp.test" ~subject:"alice-2" ~email:None)
        in
        let* () =
          ok "second UI session"
            (Store.create_ui_session db ~user_id:w.alice.id ~token_hash:"s2"
               ~expires_at:(at 3600.))
        in
        let ui_sessions () =
          Lwt_list.filter_s
            (fun hash ->
              let+ u =
                ok hash (Store.find_ui_session db ~token_hash:hash ~now:(at 0.))
              in
              u <> None)
            [ "s1"; "s2" ]
        in
        let recorded () =
          recorded db [ "identity.delete"; "user.link_url_delete" ]
        in
        let unlink id =
          Store.delete_identity db ~keep_hash:"s1" ~user_id:w.alice.id id
        in
        let strings = Alcotest.(list string) in
        let* tokens_before = tokens db w in
        Alcotest.(check (list int))
          "one of each" [ 1; 1; 1; 1 ]
          (List.map List.length tokens_before);
        let* linked = identities db in
        Alcotest.(check int)
          "alice's two, and the owner's" 3 (List.length linked);
        let nothing_changed what =
          let* l = usable_link_urls db in
          Alcotest.check strings (what ^ ": the URLs")
            [ "first"; "second"; "another's" ]
            l;
          let* l = identities db in
          Alcotest.check strings (what ^ ": the identities") linked l;
          let* l = ui_sessions () in
          Alcotest.check strings (what ^ ": the UI sessions") [ "s1"; "s2" ] l;
          let+ l = recorded () in
          Alcotest.check strings (what ^ ": recorded") [] l
        in
        let* () = expect_error "unknown" is_not_found (unlink "unknown") in
        let* () = nothing_changed "unknown" in
        (* The UI session that asked has ended meanwhile. *)
        let* r =
          Lwt_result.catch (fun () ->
              Store.as_actor
                ~access:
                  (Store.proven_by ~now:(fun () -> at 0.) (Ui_session "ended"))
                tester
                (fun () -> unlink w.identity))
        in
        Alcotest.(check bool) "refused" true (Result.is_error r);
        let* () = nothing_changed "refused" in
        (* The database fails to end the UI sessions, then to delete the
           URLs. *)
        let* () =
          Lwt_list.iter_s
            (fun table ->
              let* () = rename_table db table "moved" in
              let* r = unlink w.identity in
              Alcotest.(check bool)
                (table ^ ": failed") true (Result.is_error r);
              let* () = rename_table db "moved" table in
              nothing_changed table)
            [ "ui_sessions"; "identity_link_urls" ]
        in
        let* () = ok "unlink" (unlink w.identity) in
        let* l = usable_link_urls db in
        Alcotest.check strings "left" [ "another's" ] l;
        let unlinked =
          Printf.sprintf {|identity.delete - {"user_id":"%s"}|} w.alice.id
        and deleted =
          [
            {|user.link_url_delete alice@example.com {"reason":"identity.delete"}|};
            {|user.link_url_delete owner@example.com {"reason":"identity.delete"}|};
          ]
        in
        let* l = recorded () in
        Alcotest.check strings "recorded" (unlinked :: deleted) l;
        let* l = identities db in
        Alcotest.check strings "the other identities"
          (List.filter (fun id -> id <> w.identity) linked)
          l;
        let* l = ui_sessions () in
        Alcotest.check strings "the UI session kept" [ "s1" ] l;
        let* tokens_after = tokens db w in
        Alcotest.(check (list strings)) "the tokens" tokens_before tokens_after;
        let* () = ok "the second" (unlink second.id) in
        let+ l = recorded () in
        Alcotest.check strings "no URL left to record"
          (unlinked :: unlinked :: deleted)
          l);
    test
      "revoking an API token deletes the unused link URLs of its user, and \
       nothing else" (fun db ->
        let* w = world db in
        let* () = link_urls db w in
        let* _ =
          ok "agent token"
            (Store.create_agent_token db ~agent_id:w.bot.id ~name:"prod"
               ~token_hash:"a1" ~created_by:w.alice.id ~expires_at:None)
        in
        let* owner =
          ok "owner" (Store.find_user_by_email db "owner@example.com")
        in
        let owner = Option.get owner in
        let new_token (u : Store.user) name =
          let+ (t : Store.api_token) =
            ok name
              (Store.create_api_token db ~user_id:u.id ~name ~token_hash:name
                 ~expires_at:None)
          in
          t.id
        in
        let* second = new_token w.alice "second" in
        let* theirs = new_token owner "theirs" in
        let rest () =
          let* tokens = tokens db w in
          let* others =
            ok "the owner's" (Store.list_api_tokens db ~user_id:owner.id)
          in
          let* identities = identities db in
          let+ ui_session =
            ok "UI session"
              (Store.find_ui_session db ~token_hash:"s1" ~now:(at 0.))
          in
          Alcotest.(check bool) "the UI session" true (ui_session <> None);
          List.map (List.sort compare)
            (tokens
            @ [
                List.map (fun (k : Store.api_token) -> k.id) others; identities;
              ])
        in
        let recorded () =
          recorded db [ "token.delete"; "user.link_url_delete" ]
        in
        let revoke id = Store.delete_api_token db ~user_id:w.alice.id id in
        let strings = Alcotest.(list string) in
        let* before = rest () in
        Alcotest.(check (list int))
          "two API tokens, one of each other, the owner's, and two identities"
          [ 2; 1; 1; 1; 1; 2 ]
          (List.map List.length before);
        let nothing_changed what =
          let* l = usable_link_urls db in
          Alcotest.check strings (what ^ ": the URLs")
            [ "first"; "second"; "another's" ]
            l;
          let* l = rest () in
          Alcotest.(check (list strings)) (what ^ ": the rest") before l;
          let+ l = recorded () in
          Alcotest.check strings (what ^ ": recorded") [] l
        in
        let* () = expect_error "unknown" is_not_found (revoke "unknown") in
        let* () = nothing_changed "unknown" in
        let* () = expect_error "the owner's" is_not_found (revoke theirs) in
        let* () = nothing_changed "the owner's" in
        (* The API token that asked was revoked meanwhile. *)
        let* r =
          Lwt_result.catch (fun () ->
              Store.as_actor
                ~access:
                  (Store.proven_by ~now:(fun () -> at 0.) (Api_token "revoked"))
                tester
                (fun () -> revoke w.api_token))
        in
        Alcotest.(check bool) "refused" true (Result.is_error r);
        let* () = nothing_changed "refused" in
        (* The database fails to delete the API token, to read the URLs, to
           write the record, then only to delete the URLs. *)
        let fails what while_broken =
          let* r = while_broken (fun () -> revoke w.api_token) in
          Alcotest.(check bool) (what ^ ": failed") true (Result.is_error r);
          nothing_changed what
        in
        let* () =
          Lwt_list.iter_s
            (fun table ->
              fails table (fun f ->
                  let* () = rename_table db table "moved" in
                  let* r = f () in
                  let+ () = rename_table db "moved" table in
                  r))
            [ "api_tokens"; "identity_link_urls"; "audit_events" ]
        in
        let* () = fails "held" (while_link_urls_are_held db) in
        let* () = ok "revoke" (revoke w.api_token) in
        let* l = usable_link_urls db in
        Alcotest.check strings "left" [ "another's" ] l;
        let revoked =
          Printf.sprintf {|token.delete - {"user_id":"%s"}|} w.alice.id
        and deleted =
          [
            {|user.link_url_delete alice@example.com {"reason":"token.delete"}|};
            {|user.link_url_delete owner@example.com {"reason":"token.delete"}|};
          ]
        in
        let* l = recorded () in
        Alcotest.check strings "recorded" (revoked :: deleted) l;
        let* l = rest () in
        Alcotest.(check (list strings))
          "the rest"
          (List.map (List.filter (fun id -> id <> w.api_token)) before)
          l;
        let* () = ok "the second" (revoke second) in
        let+ l = recorded () in
        Alcotest.check strings "no URL left to record"
          (revoked :: revoked :: deleted)
          l);
    test "settings are saved together" (fun db ->
        let* w = world db in
        let save () =
          Store.as_actor
            ~access:(Store.proven_by ~now:(fun () -> at 0.) (api_token w))
            tester
            (fun () ->
              Store.requiring (owner w) (fun () ->
                  ok "settings"
                    (Store.set_settings db [ ("a", "1"); ("b", "2") ])))
        in
        let values () =
          Lwt_list.map_s (fun k -> ok k (Store.get_setting db k)) [ "a"; "b" ]
        in
        let* () = set_role Member db w in
        let* r = Lwt_result.catch save in
        Alcotest.(check bool)
          "refused" true
          (r = Error (Store.Refused (Lacks (Instance Owner))));
        let* l = values () in
        Alcotest.(check (list (option string))) "neither" [ None; None ] l;
        let* () = set_role Owner db w in
        let* () = save () in
        let+ l = values () in
        Alcotest.(check (list (option string))) "both" [ Some "1"; Some "2" ] l);
    while_locked "a write that waits for another role"
      "UPDATE users SET instance_role = 'member' WHERE id = ?" (fun _ ->
        Some (Store.Lacks (Instance Owner)));
    while_locked "a write that waits for a token's revocation"
      "DELETE FROM api_tokens WHERE user_id = ?" (fun w ->
        Some (No_proof (api_token w)));
    while_locked "a write that waits for something else"
      "UPDATE users SET password_hash = 'h2' WHERE id = ?" (fun _ -> None);
    test "a write without a need that is expected of it" (fun db ->
        let* w = world db in
        let needs = [ owner w; admin w; manages w; revokes_own w ] in
        let expecting expected needs name =
          Lwt.catch
            (fun () ->
              Store.as_actor
                ~access:(Store.proven_by ~now:(fun () -> at 0.) (api_token w))
                tester
                (fun () ->
                  Store.expecting expected
                    (List.fold_left
                       (fun f need () -> Store.requiring need f)
                       (fun () ->
                         Lwt.map
                           (fun _ -> true)
                           (ok name (Store.create_vault db ~name ~policy:Deny)))
                       needs)))
            (function Invalid_argument _ -> Lwt.return_false | e -> raise e)
        in
        let* () =
          Lwt_list.iter_s
            (fun (what, expected, its) ->
              let others = List.filter (fun n -> n <> its) needs in
              let* saved = expecting [ expected ] others (what ^ "-missing") in
              Alcotest.(check bool) (what ^ ", missing") false saved;
              let+ saved = expecting [ expected ] [ its ] what in
              Alcotest.(check bool) what true saved)
            [
              ("vault", Store.A_vault, admin w);
              ("agent", An_agent, manages w);
              ("maker", A_maker, revokes_own w);
            ]
        in
        let* saved =
          expecting [ An_agent; A_maker ] [ manages w ] "one-of-two"
        in
        Alcotest.(check bool) "one of two" false saved;
        let+ left = written db in
        Alcotest.check names "left" ([ "agent"; "maker"; "vault" ], 3) left);
    (* Writes and the role change meet in any order: all of them end, and
       the record has none of alice's after the change. *)
    test "writes of two servers while the role changes" (fun db ->
        let* w = world db in
        Test_db.with_second_store db @@ fun other ->
        let store i = if i mod 2 = 0 then db else other in
        let one i =
          let+ r =
            write (store i) (api_token w)
              ~needs:[ owner w ]
              (Printf.sprintf "v-%d" i)
          in
          r = None || r = Some (Lacks (Instance Owner))
        in
        let writes from = List.init 20 (fun i () -> one (from + i)) in
        let role () =
          let+ () = set_role Member other w in
          true
        in
        let* l =
          Lwt_unix.with_timeout 30. (fun () ->
              Lwt_list.map_p (fun f -> f ()) (writes 0 @ (role :: writes 20)))
        in
        Alcotest.(check bool) "all ended" true (List.for_all Fun.id l);
        let+ events =
          ok "audit"
            (Store.list_audit db { Store.audit_filter with audit_limit = 200 })
        in
        let rec after_role = function
          | [] -> Alcotest.fail "no role change"
          | (e : Store.audit_event) :: rest ->
              if e.event_action = "user.role" then ()
              else if e.actor.actor_label = "the tester" then
                Alcotest.fail "a write after the role change"
              else after_role rest
        in
        after_role events);
  ]

let () =
  Keystile_crypto.Crypto.init_rng ();
  Lwt_main.run
    (Alcotest_lwt.run "keystile.store"
       [
         ("opening", opening);
         ("concurrency", concurrency);
         ("vaults", vaults);
         ("credentials and services", credentials_and_services);
         ("OAuth credentials", oauth_credentials);
         ("OAuth connections", connect_flows);
         ("sessions", sessions);
         ("run tokens", run_tokens);
         ("agent tokens", agent_tokens);
         ("users", users);
         ("roles", roles);
         ("master key", master_key);
         ("logs", logs);
         ("log bytes", log_bytes);
         ("migrations", pinning);
         ("audit", audit);
         ("access when saving", access);
         ("database URLs", database_urls);
         ("same schema", same_schema);
         ("cut off", cut_off);
         ("copying", copying);
         ("oidc flows", oidc_flows);
         ("stored rows", stored_rows);
       ])
