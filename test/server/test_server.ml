open Lwt.Syntax
module Server = Keystile_server.Server
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto

let fast = { Crypto.log_n = 10; r = 8; p = 1 }
let master = "correct horse battery"
let owner = "owner password 1"

let get what p =
  let+ r = p in
  match r with Ok x -> x | Error e -> Alcotest.failf "%s: %s" what e

let fails what p =
  let+ r = p in
  match r with
  | Ok _ -> Alcotest.failf "%s: expected an error" what
  | Error e -> e

let rec rm_rf path =
  if Sys.file_exists path then
    if Sys.is_directory path then (
      Array.iter (fun f -> rm_rf (Filename.concat path f)) (Sys.readdir path);
      Unix.rmdir path)
    else Sys.remove path

let with_dir f =
  let base = Filename.temp_file "keystile-server" "" in
  Sys.remove base;
  let dir = Filename.concat base "data" in
  Lwt.finalize (fun () -> f dir) (fun () -> Lwt.return (rm_rf base))

let init ?(email = "owner@example.com") ?(master_password = master)
    ?(owner_password = owner) dir =
  Server.init ~scrypt:fast ~database:(Data_dir dir) ~master_password ~email
    ~owner_password ()

let test name f = Alcotest_lwt.test_case name `Quick (fun _ () -> with_dir f)

let data_dir_tests =
  let env l name = List.assoc_opt name l in
  [
    Alcotest_lwt.test_case_sync "data directory" `Quick (fun () ->
        let check name expected l =
          Alcotest.(check string)
            name expected
            (Server.default_data_dir ~getenv:(env l) ())
        in
        check "explicit" "/srv/ks" [ ("KEYSTILE_DATA_DIR", "/srv/ks") ];
        check "xdg" "/x/keystile"
          [ ("XDG_DATA_HOME", "/x"); ("HOME", "/home/u") ];
        check "home" "/home/u/.local/share/keystile"
          [ ("XDG_DATA_HOME", ""); ("HOME", "/home/u") ]);
  ]

let init_tests =
  [
    test "init, then unlock" (fun dir ->
        let* () = get "init" (init dir) in
        Alcotest.(check int)
          "directory mode" 0o700
          ((Unix.stat dir).st_perm land 0o777);
        Alcotest.(check int)
          "database mode" 0o600
          ((Unix.stat (Server.db_path dir)).st_perm land 0o777);
        Server.with_store (Data_dir dir) (fun store ->
            let* _ =
              get "unlock" (Server.unlock store ~master_password:master)
            in
            let* e =
              fails "wrong"
                (Server.unlock store ~master_password:"nope nope nope")
            in
            Alcotest.(check string) "message" "wrong master password" e;
            let* pem = get "ca" (Server.ca_pem store) in
            Alcotest.(check bool)
              "pem" true
              (String.starts_with ~prefix:"-----BEGIN CERTIFICATE-----" pem);
            let+ users = Store.list_users store in
            match users with
            | Ok [ u ] ->
                Alcotest.(check string) "email" "owner@example.com" u.email;
                Alcotest.(check bool)
                  "owner" true
                  (u.instance_role = Keystile_core.Role.Owner);
                Alcotest.(check bool)
                  "password" true
                  (Crypto.verify_password owner ~hash:u.password_hash);
                Ok ()
            | _ -> Alcotest.fail "one owner expected")
        |> get "store");
    test "init twice is refused" (fun dir ->
        let* () = get "init" (init dir) in
        let+ e = fails "again" (init dir) in
        Alcotest.(check bool)
          "message" true
          (String.starts_with ~prefix:"keystile is already initialized" e));
    test "short passwords and bad emails are refused" (fun dir ->
        let* _ = fails "master" (init ~master_password:"short" dir) in
        let* _ = fails "owner" (init ~owner_password:"short" dir) in
        let+ _ = fails "email" (init ~email:"owner" dir) in
        Alcotest.(check bool) "nothing created" false (Sys.file_exists dir));
    test "no database" (fun dir ->
        let+ _ =
          fails "store"
            (Server.with_store (Data_dir dir) (fun _ -> Lwt.return (Ok ())))
        in
        ());
  ]

let unreachable = Uri.of_string "postgresql://keystile@127.0.0.1:1/keystile"

(* Runs SQL on its own connection: [query] returns the first column of the
   rows, [exec] runs statements that return none. *)
let on url f =
  let* c = Caqti_lwt_unix.connect url in
  match c with
  | Error e -> Alcotest.fail (Caqti_error.show e)
  | Ok (module C : Caqti_lwt.CONNECTION) ->
      Lwt.finalize (fun () -> f (module C : Caqti_lwt.CONNECTION)) C.disconnect

let caqti p =
  let+ r = p in
  match r with Ok x -> x | Error e -> Alcotest.fail (Caqti_error.show e)

let query url s =
  on url (fun (module C) ->
      caqti
        (C.collect_list
           Caqti_request.Infix.(Caqti_type.(unit ->* string) ~oneshot:true s)
           ()))

let exec url statements =
  on url (fun (module C) ->
      Lwt_list.iter_s
        (fun s ->
          caqti
            (C.exec
               Caqti_request.Infix.(Caqti_type.(unit ->. unit) ~oneshot:true s)
               ()))
        statements)

let tables url =
  query url
    "SELECT table_name::text FROM information_schema.tables WHERE table_schema \
     = current_schema() ORDER BY 1"

let migrate_tests =
  [
    test "a dry run counts the rows" (fun dir ->
        let* () = get "init" (init dir) in
        let+ counts =
          get "dry run"
            (Server.migrate_db ~data_dir:dir ~url:unreachable ~dry_run:true)
        in
        List.iter
          (fun t -> Alcotest.(check int) t 1 (List.assoc t counts))
          [ "master_key"; "ca"; "users" ];
        Alcotest.(check int) "vaults" 0 (List.assoc "vaults" counts));
    test "no database to copy" (fun dir ->
        let+ e =
          fails "copy"
            (Server.migrate_db ~data_dir:dir ~url:unreachable ~dry_run:false)
        in
        Alcotest.(check bool)
          "message" true
          (String.starts_with ~prefix:"there is no database" e));
  ]
  @
  match Test_db.postgres with
  | None -> []
  | Some _ ->
      [
        test "the copy opens with the same master password" (fun dir ->
            let* () = get "init" (init dir) in
            Test_db.with_store (fun _ ->
                let url = Option.get (Test_db.current_url ()) in
                let* _ =
                  get "copy"
                    (Server.migrate_db ~data_dir:dir ~url ~dry_run:false)
                in
                Server.with_store (Url url) (fun store ->
                    let* _ =
                      get "unlock" (Server.unlock store ~master_password:master)
                    in
                    let+ pem = get "ca" (Server.ca_pem store) in
                    Alcotest.(check bool)
                      "pem" true
                      (String.starts_with ~prefix:"-----BEGIN CERTIFICATE-----"
                         pem);
                    Ok ())
                |> get "store"));
        (* A wrong URL may name another keystile's database: it is neither
           upgraded nor written. *)
        test "a target of another version is left as it is" (fun dir ->
            let* () = get "init" (init dir) in
            Test_db.with_store (fun _ ->
                let url = Option.get (Test_db.current_url ()) in
                let older = string_of_int (Store.latest_schema_version - 1) in
                let* () =
                  exec url [ "UPDATE schema_version SET version = " ^ older ]
                in
                let* e =
                  fails "copy"
                    (Server.migrate_db ~data_dir:dir ~url ~dry_run:false)
                in
                Alcotest.(check bool)
                  ("message: " ^ e) true
                  (String.starts_with
                     ~prefix:
                       ("the database to copy to has schema version " ^ older)
                     e);
                let+ v =
                  query url "SELECT CAST(version AS TEXT) FROM schema_version"
                in
                Alcotest.(check (list string)) "version" [ older ] v));
        test "a database that is not keystile's is left as it is" (fun dir ->
            let* () = get "init" (init dir) in
            Test_db.with_store (fun _ ->
                let url = Option.get (Test_db.current_url ()) in
                let* schema = query url "SELECT current_schema()::text" in
                let schema = List.hd schema in
                let* () =
                  exec url
                    [
                      "DROP SCHEMA " ^ schema ^ " CASCADE";
                      "CREATE SCHEMA " ^ schema;
                      "CREATE TABLE other (x INTEGER)";
                    ]
                in
                let* e =
                  fails "copy"
                    (Server.migrate_db ~data_dir:dir ~url ~dry_run:false)
                in
                Alcotest.(check bool)
                  ("message: " ^ e) true
                  (String.starts_with
                     ~prefix:"the database to copy to has tables" e);
                let+ t = tables url in
                Alcotest.(check (list string)) "tables" [ "other" ] t));
      ]

(* On PostgreSQL: inits run at once on an empty database. One writes the
   key, the CA and the owner; the others stop, and the database opens with
   the winner's master password. The inits meet only now and then, so the
   test runs a few rounds. *)
let concurrent_init_tests =
  match Test_db.postgres with
  | None -> []
  | Some _ ->
      let rec rounds n f =
        if n = 0 then Lwt.return_unit
        else
          let* () = f () in
          rounds (n - 1) f
      in
      [
        Alcotest_lwt.test_case "inits run at once: one wins" `Quick (fun _ () ->
            rounds 5 @@ fun () ->
            Test_db.with_store (fun store ->
                let url = Option.get (Test_db.current_url ()) in
                let one i =
                  Server.init ~scrypt:fast ~database:(Url url)
                    ~master_password:(Printf.sprintf "master password %d" i)
                    ~email:(Printf.sprintf "owner%d@example.com" i)
                    ~owner_password:owner ()
                in
                let* results = Lwt.all (List.map one (List.init 8 Fun.id)) in
                let winners =
                  List.filteri (fun _ r -> Result.is_ok r) results
                  |> List.length
                in
                Alcotest.(check int) "one init succeeds" 1 winners;
                List.iter
                  (function
                    | Ok () -> ()
                    | Error e ->
                        Alcotest.(check bool)
                          ("refused: " ^ e) true
                          (String.starts_with
                             ~prefix:"keystile is already initialized" e))
                  results;
                let i =
                  let rec find i = function
                    | Ok () :: _ -> i
                    | _ :: l -> find (i + 1) l
                    | [] -> assert false
                  in
                  find 0 results
                in
                let* dek =
                  get "unlock"
                    (Server.unlock store
                       ~master_password:(Printf.sprintf "master password %d" i))
                in
                (* The CA is there, and its key opens with that data key. *)
                let* _ = get "CA" (Server.ca_pem store) in
                let* _ =
                  get "CA key" (Keystile_ca.Ca.load_or_create store dek)
                in
                let+ users = Store.list_users store in
                match users with
                | Ok [ u ] ->
                    Alcotest.(check string)
                      "owner"
                      (Printf.sprintf "owner%d@example.com" i)
                      u.email
                | _ -> Alcotest.fail "one owner expected"));
      ]

let log_entry ~vault_id time : Store.log_entry =
  {
    log_id = 0;
    time;
    vault_id;
    agent_name = "bot";
    session_id = None;
    session_label = None;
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

let retention_tests =
  [
    test "retention and trimming" (fun dir ->
        let* () = get "init" (init dir) in
        Server.with_store (Data_dir dir) (fun store ->
            let* r = Server.retention store in
            Alcotest.(check int) "days" 7 r.days;
            Alcotest.(check int) "rows" 10_000 r.max_rows_per_vault;
            let* _ = Store.set_setting store "log_retention_days" "1" in
            let* r = Server.retention store in
            Alcotest.(check int) "days" 1 r.days;
            let* vault = Store.create_vault store ~name:"main" ~policy:Deny in
            let vault = Result.get_ok vault in
            let now = Ptime_clock.now () in
            let old =
              Option.get (Ptime.sub_span now (Ptime.Span.of_int_s 172_800))
            in
            let* _ =
              Store.insert_log store (log_entry ~vault_id:vault.id old)
            in
            let* _ =
              Store.insert_log store (log_entry ~vault_id:vault.id now)
            in
            (* The record of changes keeps 30 days at least. *)
            let* _ = Store.set_setting store "audit_retention_days" "1" in
            let* r = Server.retention store in
            Alcotest.(check int) "audit days" 30 r.audit_days;
            let days_ago d =
              Option.get (Ptime.sub_span now (Ptime.Span.of_int_s (d * 86_400)))
            in
            let* _ =
              Store.in_transaction store (fun (module C) ->
                  Lwt_list.fold_left_s
                    (fun acc t ->
                      match acc with
                      | Error _ -> Lwt.return acc
                      | Ok () ->
                          C.exec
                            Caqti_request.Infix.(
                              (Caqti_type.string ->. Caqti_type.unit)
                                {|INSERT INTO audit_events (time, actor_kind,
                                    actor_label, auth_kind, action, target_kind,
                                    changes)
                                  VALUES (?, 'system', 'system', 'system',
                                    'test.old', 'test', '{}')|})
                            (Ptime.to_rfc3339 ~tz_offset_s:0 ~frac_s:6 t))
                    (Ok ())
                    [ days_ago 31; days_ago 29 ])
            in
            let* () = get "trim" (Server.trim_logs store ~now) in
            let* logs =
              Store.list_logs store ~vault_id:vault.id Store.default_filter
            in
            let+ audit =
              Store.list_audit store
                { Store.audit_filter with audit_action = Some "test.old" }
            in
            match (logs, audit) with
            | Ok l, Ok a ->
                Alcotest.(check int) "rows left" 1 (List.length l);
                Alcotest.(check int) "records left" 1 (List.length a);
                Ok ()
            | Error e, _ | _, Error e -> Error (Store.error_message e))
        |> get "store");
    test "a retention whose seconds overflow keeps every log" (fun dir ->
        let* () = get "init" (init dir) in
        Server.with_store (Data_dir dir) (fun store ->
            let* vault = Store.create_vault store ~name:"main" ~policy:Deny in
            let vault_id = (Result.get_ok vault).id in
            let now = Ptime_clock.now () in
            let year_ago =
              Option.get (Ptime.sub_span now (Ptime.Span.of_int_s 31_536_000))
            in
            let* () =
              Lwt_list.iter_s
                (fun time ->
                  Lwt.map Result.get_ok
                    (Store.insert_log store (log_entry ~vault_id time)))
                [ year_ago; now ]
            in
            let+ () =
              Lwt_list.iter_s
                (fun days ->
                  let days = string_of_int days in
                  let* r = Store.set_setting store "log_retention_days" days in
                  Result.get_ok r;
                  let* () = get "trim" (Server.trim_logs store ~now) in
                  let+ logs =
                    Store.list_logs store ~vault_id Store.default_filter
                  in
                  Alcotest.(check int)
                    (days ^ " days: rows left")
                    2
                    (List.length (Result.get_ok logs)))
                (* As seconds, the last one wraps around to -86400: tomorrow. *)
                [ max_int / 86_400; (max_int / 86_400) + 1; max_int ]
            in
            Ok ())
        |> get "store");
  ]

let read_status ic =
  let+ line = Lwt_io.read_line ic in
  int_of_string (List.nth (String.split_on_char ' ' line) 1)

let serve_config dir : Server.config =
  {
    database = Data_dir dir;
    api = None;
    web_socket = None;
    proxy = Some (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    proxy_public = None;
    allow_private = [];
    upstream_authenticator =
      Some (X509.Authenticator.chain_of_trust ~time:(fun () -> None) []);
    resolve = Some (fun _ -> Lwt.return []);
    secure_cookies = false;
    trusted_proxies = [];
    proxy_limits = Keystile_proxy.Proxy.default_limits;
    web_limits = Keystile_server.Web_listener.default_limits;
    oidc = None;
    password_login = true;
    public_url = None;
    max_sessions_per_agent = Keystile_store.Store.max_active_sessions;
  }

(* Stops a server and waits until it has closed the database. *)
let stop server =
  Lwt.cancel server;
  (* A database call in progress, as in the log trimming, does not stop on
     cancel; the server would then go on, so do not wait for long. *)
  Lwt.pick
    [
      Lwt.catch (fun () -> Lwt.map ignore server) (fun _ -> Lwt.return_unit);
      Lwt_unix.sleep 2.;
    ]

(* Starts the Web API on a free port. *)
let start_web dir web_limits =
  let ready, wake = Lwt.wait () in
  let server =
    Server.serve
      {
        (serve_config dir) with
        api = Some (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
        proxy = None;
        web_limits;
      }
      ~master_password:master
      ~on_ready:(function
        | Server.Api addr -> Lwt.wakeup_later wake addr | Server.Proxy _ -> ())
  in
  let+ addr =
    Lwt.pick
      [
        ready;
        Lwt.map (fun _ -> Alcotest.fail "server stopped") (Lwt.protected server);
      ]
  in
  (server, addr)

let serve_tests =
  [
    test "the server runs the proxy" (fun dir ->
        let* () = get "init" (init dir) in
        let ready, wake = Lwt.wait () in
        let server =
          Server.serve (serve_config dir) ~master_password:master
            ~on_ready:(function
            | Server.Proxy addr -> Lwt.wakeup_later wake addr
            | Server.Api _ -> ())
        in
        let* addr =
          Lwt.pick
            [
              ready;
              Lwt.map
                (fun _ -> Alcotest.fail "server stopped")
                (Lwt.protected server);
            ]
        in
        let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
        let* () = Lwt_unix.connect fd addr in
        let ic = Lwt_io.of_fd ~mode:Lwt_io.Input fd
        and oc = Lwt_io.of_fd ~mode:Lwt_io.Output fd in
        let* () =
          Lwt_io.write oc
            "CONNECT api.example.com:443 HTTP/1.1\r\n\
             Host: api.example.com:443\r\n\
             \r\n"
        in
        let* () = Lwt_io.flush oc in
        let* status = read_status ic in
        let+ () = stop server in
        Alcotest.(check int) "status" 407 status);
    test "large bodies to the Web API are refused without reading them"
      (fun dir ->
        let* () = get "init" (init dir) in
        let* server, addr =
          start_web dir Keystile_server.Web_listener.default_limits
        in
        let connect () =
          let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
          let+ () = Lwt_unix.connect fd addr in
          ( Lwt_io.of_fd ~mode:Lwt_io.Input fd,
            Lwt_io.of_fd ~mode:Lwt_io.Output fd )
        in
        let head encoding =
          "POST /login HTTP/1.1\r\n\
           Host: 127.0.0.1\r\n\
           Content-Type: application/x-www-form-urlencoded\r\n" ^ encoding
          ^ "\r\n\r\n"
        in
        (* Sends the headers, then up to 8 MiB of body while the response is
           read. *)
        let attempt encoding chunk =
          let* ic, oc = connect () in
          let* () = Lwt_io.write oc (head encoding) in
          let rec body n =
            if n = 0 then Lwt.return_unit
            else
              let* () = Lwt_io.write oc chunk in
              body (n - 1)
          in
          Lwt.async (fun () ->
              Lwt.catch
                (fun () ->
                  let* () = Lwt_io.flush oc in
                  body 128)
                (fun _ -> Lwt.return_unit));
          let* status = Lwt_unix.with_timeout 10. (fun () -> read_status ic) in
          let+ () =
            Lwt.catch (fun () -> Lwt_io.close ic) (fun _ -> Lwt.return_unit)
          in
          status
        in
        let block = String.make 65536 'x' in
        let* fixed = attempt "Content-Length: 1000000000" block in
        let* chunked =
          attempt "Transfer-Encoding: chunked"
            (Printf.sprintf "%x\r\n%s\r\n" (String.length block) block)
        in
        let+ () = stop server in
        Alcotest.(check int) "Content-Length" 413 fixed;
        Alcotest.(check int) "chunked" 413 chunked);
    test "idle connections to the Web API are closed" (fun dir ->
        let* () = get "init" (init dir) in
        let* server, addr =
          start_web dir { max_connections = 32; request_timeout = 0.2 }
        in
        let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
        let* () = Lwt_unix.connect fd addr in
        let ic = Lwt_io.of_fd ~mode:Lwt_io.Input fd in
        (* Half of a request's headers, then nothing. *)
        let half = "GET /healthz HTTP/1.1\r\nHo" in
        let* _ = Lwt_unix.write_string fd half 0 (String.length half) in
        let* rest = Lwt_unix.with_timeout 2. (fun () -> Lwt_io.read ic) in
        let+ () = stop server in
        Alcotest.(check string) "closed" "" rest);
    test "connections to the Web API over the limit wait" (fun dir ->
        let* () = get "init" (init dir) in
        let* server, addr =
          start_web dir { max_connections = 1; request_timeout = 1. }
        in
        let connect () =
          let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
          let+ () = Lwt_unix.connect fd addr in
          fd
        in
        let* first = connect () in
        let* () = Lwt_unix.sleep 0.1 in
        let* second = connect () in
        let request = "GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n" in
        let* _ =
          Lwt_unix.write_string second request 0 (String.length request)
        in
        let status = read_status (Lwt_io.of_fd ~mode:Lwt_io.Input second) in
        let* early =
          Lwt.pick
            [
              (let+ () = Lwt_unix.sleep 0.3 in
               false);
              (let+ _ = Lwt.protected status in
               true);
            ]
        in
        Alcotest.(check bool) "waits while the first is open" false early;
        (* The first sends nothing, so it is dropped after a second. *)
        let* status = Lwt_unix.with_timeout 3. (fun () -> status) in
        Alcotest.(check int) "served once the first is dropped" 200 status;
        let* () = Lwt_unix.close first in
        (* A client that closes after its answer frees its place at once. *)
        let* () = Lwt_unix.close second in
        let* third = connect () in
        let* _ =
          Lwt_unix.write_string third request 0 (String.length request)
        in
        let* status =
          Lwt_unix.with_timeout 0.5 (fun () ->
              read_status (Lwt_io.of_fd ~mode:Lwt_io.Input third))
        in
        let+ () = stop server in
        Alcotest.(check int) "served after a close" 200 status);
    test "a wrong master password stops the server" (fun dir ->
        let* () = get "init" (init dir) in
        let+ e =
          fails "serve"
            (Server.serve (serve_config dir) ~master_password:"wrong password!"
               ~on_ready:(fun _ -> ()))
        in
        Alcotest.(check string) "message" "wrong master password" e);
  ]

let listening_socket () =
  let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt fd Unix.SO_REUSEADDR true;
  Unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen fd 8;
  (fd, Unix.getsockname fd)

let free_port () =
  let fd, addr = listening_socket () in
  Unix.close fd;
  addr

let within seconds what p =
  Lwt.pick
    [
      p;
      (let* () = Lwt_unix.sleep seconds in
       Alcotest.failf "%s: still running after %.0f seconds" what seconds);
    ]

let api_tests =
  [
    test "the server stops when the API cannot listen" (fun dir ->
        let* () = get "init" (init dir) in
        let taken, addr = listening_socket () in
        let api_ready = ref false in
        let+ e =
          Lwt.finalize
            (fun () ->
              within 10. "serve"
                (fails "serve"
                   (Server.serve
                      { (serve_config dir) with api = Some addr }
                      ~master_password:master
                      ~on_ready:(function
                        | Server.Api _ -> api_ready := true
                        | Server.Proxy _ -> ()))))
            (fun () -> Lwt.return (Unix.close taken))
        in
        Alcotest.(check bool) "API not ready" false !api_ready;
        Alcotest.(check bool)
          "message" true
          (String.starts_with ~prefix:"cannot listen on 127.0.0.1:" e));
    test "the API is ready once it listens" (fun dir ->
        let* () = get "init" (init dir) in
        let addr = free_port () in
        let ready, wake = Lwt.wait () in
        let server =
          Server.serve
            { (serve_config dir) with api = Some addr }
            ~master_password:master
            ~on_ready:(function
              | Server.Api a -> Lwt.wakeup_later wake a | Server.Proxy _ -> ())
        in
        let* a =
          within 10. "ready"
            (* choose, not pick: pick would cancel the server. *)
            (Lwt.choose
               [
                 ready;
                 Lwt.map
                   (function
                     | Ok () -> Alcotest.fail "server stopped"
                     | Error e -> Alcotest.failf "server stopped: %s" e)
                   server;
               ])
        in
        let show = function
          | Unix.ADDR_INET (h, p) ->
              Printf.sprintf "%s:%d" (Unix.string_of_inet_addr h) p
          | Unix.ADDR_UNIX p -> p
        in
        Alcotest.(check string) "address" (show addr) (show a);
        (* Connecting right after on_ready must succeed. *)
        let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
        let* () = Lwt_unix.connect fd addr in
        let+ () = Lwt_unix.close fd in
        Lwt.cancel server);
  ]

let oidc_settings : Server.oidc =
  {
    public_url = "https://keystile.example/";
    issuer = "https://idp.example";
    client_id = "keystile";
    client_secret = None;
    name = "IdP";
    ca_file = None;
    create_users = false;
    create_users_claim = None;
  }

let no_http =
  {
    Keystile_oidc.Oidc.get = (fun _ -> Lwt.fail_with "no network");
    post_form = (fun _ ~headers:_ _ -> Lwt.fail_with "no network");
  }

let oidc_tests =
  let check what config expected =
    match Server.oidc_client ~http:no_http config with
    | Ok o -> (
        match expected with
        | Ok redirect ->
            Alcotest.(check (option string))
              what redirect
              (Option.map
                 (fun (o : Keystile_web.Api.oidc) ->
                   (Keystile_oidc.Oidc.config o.client).redirect_uri)
                 o)
        | Error _ -> Alcotest.failf "%s: accepted" what)
    | Error e -> (
        match expected with
        | Error sub ->
            if
              not
                (String.length e >= String.length sub
                && String.sub e 0 (String.length sub) = sub)
            then Alcotest.failf "%s: %s" what e
        | Ok _ -> Alcotest.failf "%s: %s" what e)
  in
  let base = serve_config "/nonexistent" in
  [
    Alcotest_lwt.test_case_sync "the OpenID Connect settings are checked" `Quick
      (fun () ->
        check "none" base (Ok None);
        check "passwords off without a provider"
          { base with password_login = false }
          (Error "--no-password-login needs --oidc-issuer");
        check "the redirect URI"
          { base with oidc = Some oidc_settings; password_login = false }
          (Ok (Some "https://keystile.example/oidc/callback"));
        check "a path in the public URL"
          {
            base with
            oidc =
              Some
                {
                  oidc_settings with
                  public_url = "https://example.com/keystile";
                };
          }
          (Ok (Some "https://example.com/keystile/oidc/callback"));
        check "plain HTTP to the provider"
          {
            base with
            oidc = Some { oidc_settings with issuer = "http://idp.example" };
          }
          (Error "--oidc-issuer");
        check "HTTP to a provider on loopback"
          {
            base with
            oidc = Some { oidc_settings with issuer = "http://127.0.0.1:9000" };
          }
          (Ok (Some "https://keystile.example/oidc/callback"));
        check "no client ID"
          { base with oidc = Some { oidc_settings with client_id = "" } }
          (Error "--oidc-client-id");
        (* Without a claim, anyone the provider lets in would get a user. *)
        check "creating users without a claim"
          { base with oidc = Some { oidc_settings with create_users = true } }
          (Error "--oidc-create-users needs --oidc-create-users-claim");
        check "a claim without creating users"
          {
            base with
            oidc =
              Some
                {
                  oidc_settings with
                  create_users_claim = Some "groups=keystile-users";
                };
          }
          (Error "--oidc-create-users-claim needs --oidc-create-users");
        List.iter
          (fun c ->
            check ("the claim " ^ c)
              {
                base with
                oidc =
                  Some
                    {
                      oidc_settings with
                      create_users = true;
                      create_users_claim = Some c;
                    };
              }
              (Error "--oidc-create-users-claim:"))
          [
            "groups";
            "=x";
            "groups=";
            "gr oups=x";
            "groups=a\tb";
            "groups=a\nb";
            "groups=a\x7fb";
            "groups=a\xc2\x85b";
            "groups=\xff";
            "groups=" ^ String.make 256 'a';
          ];
        List.iter
          (fun c ->
            check ("the claim " ^ c)
              {
                base with
                oidc =
                  Some
                    {
                      oidc_settings with
                      create_users = true;
                      create_users_claim = Some c;
                    };
              }
              (Ok (Some "https://keystile.example/oidc/callback")))
          [ "groups=keystile users"; "groups=開発チーム"; "groups=é" ];
        check "creating users with a claim"
          {
            base with
            oidc =
              Some
                {
                  oidc_settings with
                  create_users = true;
                  create_users_claim = Some "groups=keystile=users";
                };
          }
          (Ok (Some "https://keystile.example/oidc/callback"));
        check "a public URL that is not one"
          {
            base with
            oidc = Some { oidc_settings with public_url = "keystile.example" };
          }
          (Error "--public-url");
        check "a query in the public URL"
          {
            base with
            oidc =
              Some { oidc_settings with public_url = "https://k.example/?a=b" };
          }
          (Error "--public-url"));
    Alcotest_lwt.test_case_sync
      "connecting OAuth credentials needs a public URL" `Quick (fun () ->
        let callback public_url =
          Result.map (Option.map Uri.to_string)
            (Server.connect_callback { base with public_url })
        in
        let r = Alcotest.(result (option string) pass) in
        Alcotest.check r "off" (Ok None) (callback None);
        Alcotest.check r "on"
          (Ok (Some "https://example.com/keystile/oauth/callback"))
          (callback (Some "https://example.com/keystile/"));
        Alcotest.(check bool)
          "not a URL" true
          (Result.is_error (callback (Some "keystile.example"))));
    Alcotest_lwt.test_case
      "the server does not start with passwords off and no provider" `Quick
      (fun _ () ->
        let+ r =
          Server.serve { base with password_login = false } ~master_password:"x"
            ~on_ready:(fun _ -> ())
        in
        Alcotest.(check (result unit string))
          "refused" (Error "--no-password-login needs --oidc-issuer") r);
  ]

(* A request over a Unix socket; the status of the answer. *)
let socket_request path ?(xff = []) ~password () =
  let fd = Lwt_unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let* () = Lwt_unix.connect fd (Unix.ADDR_UNIX path) in
  let ic = Lwt_io.of_fd ~mode:Lwt_io.input fd in
  let oc = Lwt_io.of_fd ~mode:Lwt_io.output fd in
  let body = {|{"name": "cli"}|} in
  let auth = Base64.encode_string ("owner@example.com:" ^ password) in
  let* () =
    Lwt_io.write oc
      (Printf.sprintf
         "POST /api/v1/tokens HTTP/1.1\r\n\
          Host: keystile\r\n\
          Authorization: Basic %s\r\n\
          %sContent-Type: application/json\r\n\
          Content-Length: %d\r\n\
          Connection: close\r\n\
          \r\n\
          %s"
         auth
         (String.concat ""
            (List.map (fun v -> "X-Forwarded-For: " ^ v ^ "\r\n") xff))
         (String.length body) body)
  in
  let* () = Lwt_io.flush oc in
  Lwt.finalize (fun () -> read_status ic) (fun () -> Lwt_unix.close fd)

(* Starts the server with the Web API on a free port and on a socket. *)
let start_socket dir ?group path =
  let ready, wake = Lwt.wait () in
  let server =
    Server.serve
      {
        (serve_config dir) with
        api = Some (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
        web_socket = Some { path; group };
        proxy = None;
      }
      ~master_password:master
      ~on_ready:(function
        | Server.Api _ -> Lwt.wakeup_later wake () | Server.Proxy _ -> ())
  in
  let+ () =
    within 10. "ready"
      (Lwt.choose
         [
           ready;
           Lwt.map
             (function
               | Ok () -> Alcotest.fail "server stopped"
               | Error e -> Alcotest.failf "server stopped: %s" e)
             server;
         ])
  in
  server

module Web_listener = Keystile_server.Web_listener

(* Listens on [path] directly; the error, or the socket's stat. *)
let listen_at ?group path =
  let* r = Web_listener.listen_unix ~path ~group in
  match r with
  | Error e -> Lwt.return (Error e)
  | Ok fd ->
      let st = Unix.stat path in
      let+ () = Lwt_unix.close fd in
      Web_listener.remove_unix path;
      Ok st

(* A directory with this mode inside [dir]. *)
let sub_dir dir name perm =
  let d = Filename.concat dir name in
  Unix.mkdir d 0o700;
  Unix.chmod d perm;
  d

let socket_tests =
  [
    test "without a group the socket has keystile's, mode 0660" (fun dir ->
        let* () = get "init" (init dir) in
        let+ st = get "listen" (listen_at (Filename.concat dir "web.sock")) in
        Alcotest.(check int) "group" (Unix.getegid ()) st.st_gid;
        Alcotest.(check int) "mode" 0o660 (st.st_perm land 0o777));
    test "the socket's directory must be keystile's alone" (fun dir ->
        let* () = get "init" (init dir) in
        let try_in d = listen_at (Filename.concat d "web.sock") in
        let refused name perm =
          let d = sub_dir dir name perm in
          let+ e = fails name (try_in d) in
          Alcotest.(check bool)
            (name ^ ": " ^ e)
            true
            (String.ends_with ~suffix:"its group or others can write to it" e)
        in
        let* () = refused "open" 0o777 in
        let* () = refused "sticky" 0o1777 in
        let* () = refused "group" 0o770 in
        let* _ = get "0700" (try_in (sub_dir dir "private" 0o700)) in
        let* _ = get "0755" (try_in (sub_dir dir "readable" 0o755)) in
        let link = Filename.concat dir "link" in
        Unix.symlink (Filename.concat dir "private") link;
        let+ e = fails "symlink" (try_in link) in
        Unix.unlink link;
        Alcotest.(check bool)
          e true
          (String.ends_with ~suffix:"it is not a directory" e));
    test "a group keystile is not a member of is refused" (fun dir ->
        let* () = get "init" (init dir) in
        (* A group that chown refuses: membership can be wider than
           getgroups says, as on macOS. *)
        let probe = Filename.concat dir "probe" in
        close_out (open_out probe);
        let other =
          List.find_map
            (fun g ->
              match Unix.chown probe (-1) (Unix.getgrnam g).Unix.gr_gid with
              | () -> None
              | exception Unix.Unix_error (Unix.EPERM, _, _) -> Some g
              | exception (Not_found | Unix.Unix_error _) -> None)
            [ "root"; "wheel"; "daemon"; "nogroup"; "nobody"; "nixbld" ]
        in
        match other with
        | _ when Unix.geteuid () = 0 -> Lwt.return_unit
        | None -> Lwt.return_unit
        | Some g ->
            let path = Filename.concat dir "web.sock" in
            let+ e = fails "listen" (listen_at ~group:g path) in
            Alcotest.(check string)
              "message"
              (Printf.sprintf
                 "cannot listen on %s: keystile is not a member of group %s"
                 path g)
              e;
            Alcotest.(check bool) "removed" false (Sys.file_exists path));
    test "a Unix socket counts each client behind the proxy" (fun dir ->
        let* () = get "init" (init dir) in
        let path = Filename.concat dir "web.sock" in
        (* The process's own group, which it is a member of. *)
        let group =
          match Unix.getgrgid (Unix.getgid ()) with
          | g -> Some g.Unix.gr_name
          | exception Not_found -> None
        in
        let* server = start_socket dir ?group path in
        let st = Unix.stat path in
        Alcotest.(check int) "mode" 0o660 (st.st_perm land 0o777);
        Alcotest.(check int) "group" (Unix.getgid ()) st.st_gid;
        let* () =
          Lwt_list.iter_s
            (fun _ ->
              let+ s =
                socket_request path ~xff:[ "203.0.113.1" ]
                  ~password:"wrong password!" ()
              in
              Alcotest.(check int) "wrong" 401 s)
            (List.init 5 Fun.id)
        in
        let* s =
          socket_request path ~xff:[ "203.0.113.1" ] ~password:owner ()
        in
        Alcotest.(check int) "the one who failed" 429 s;
        let* s =
          socket_request path ~xff:[ "203.0.113.2" ] ~password:owner ()
        in
        Alcotest.(check int) "another client" 201 s;
        let+ () = stop server in
        Alcotest.(check bool) "removed" false (Sys.file_exists path));
    test "a socket left by a stopped server is replaced" (fun dir ->
        let* () = get "init" (init dir) in
        let path = Filename.concat dir "web.sock" in
        let fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
        Unix.bind fd (Unix.ADDR_UNIX path);
        Unix.close fd;
        let* server = start_socket dir path in
        let* s = socket_request path ~password:owner () in
        Alcotest.(check int) "served" 201 s;
        (* A second server does not take the socket of the first. *)
        let* e =
          within 10. "second"
            (fails "second"
               (Server.serve
                  {
                    (serve_config dir) with
                    api = Some (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
                    web_socket = Some { path; group = None };
                    proxy = None;
                  }
                  ~master_password:master
                  ~on_ready:(fun _ -> ())))
        in
        Alcotest.(check string)
          "in use"
          (Printf.sprintf
             "cannot listen on %s: another server is listening there" path)
          e;
        stop server);
  ]

let proxy_address_tests =
  let ok s expected =
    Alcotest_lwt.test_case_sync s `Quick (fun () ->
        Alcotest.(check (result (pair string int) string))
          s (Ok expected)
          (Server.parse_proxy_address s))
  and bad s =
    Alcotest_lwt.test_case_sync ("refuses " ^ s) `Quick (fun () ->
        Alcotest.(check bool)
          s true
          (Result.is_error (Server.parse_proxy_address s)))
  in
  [
    ok "keystile:14322" ("keystile", 14322);
    ok "proxy.internal.example:80" ("proxy.internal.example", 80);
    ok "keystile_proxy:14322" ("keystile_proxy", 14322);
    ok "192.0.2.10:14322" ("192.0.2.10", 14322);
    ok "[fd00::1]:14322" ("fd00::1", 14322);
    ok "[::1]:65535" ("::1", 65535);
    bad "keystile";
    bad "keystile:";
    bad ":14322";
    bad "keystile:0";
    bad "keystile:65536";
    bad "keystile:+80";
    bad "0.0.0.0:14322";
    bad "[::]:14322";
    bad "fd00::1:14322";
    bad "[192.0.2.10]:14322";
    bad "[keystile]:14322";
    bad "http://keystile:14322";
    bad "user@keystile:14322";
    bad "-keystile:14322";
    bad "a..b:14322";
    bad "10.0.0.256:14322";
    bad "0:14322";
    bad "1.2.3:1";
    bad "[[fd00::1]]:1";
  ]

let () =
  Lwt_main.run
    (Alcotest_lwt.run "keystile.server"
       [
         ("data directory", data_dir_tests);
         ("init", init_tests);
         ("concurrent init", concurrent_init_tests);
         ("migrate-db", migrate_tests);
         ("retention", retention_tests);
         ("serve", serve_tests);
         ("socket", socket_tests);
         ("proxy address", proxy_address_tests);
         ("api", api_tests);
         ("oidc", oidc_tests);
       ])
