open Lwt.Syntax
module Store = Keystile_store.Store

let postgres =
  match Sys.getenv_opt "KEYSTILE_TEST_DATABASE_URL" with
  | Some "" | None -> None
  | Some u -> Some (Uri.of_string u)

let get what p =
  Lwt.map
    (function
      | Ok x -> x | Error e -> failwith (what ^ ": " ^ Store.error_message e))
    p

(* The test executables run at the same time, on one database: each one has
   its own schema, emptied before each test. *)
let schema = Printf.sprintf "keystile_test_%d" (Unix.getpid ())
let current : Uri.t option ref = ref None

let on_server url statements =
  let* c = Caqti_lwt_unix.connect url in
  match c with
  | Error e -> failwith (Caqti_error.show e)
  | Ok (module C : Caqti_lwt.CONNECTION) ->
      let exec s =
        let+ r =
          C.exec (Caqti_request.Infix.(Caqti_type.(unit ->. unit)) s) ()
        in
        match r with Ok () -> () | Error e -> failwith (Caqti_error.show e)
      in
      let* () = Lwt_list.iter_s exec statements in
      C.disconnect ()

let drop = "DROP SCHEMA IF EXISTS " ^ schema ^ " CASCADE"
let empty_schema url = on_server url [ drop; "CREATE SCHEMA " ^ schema ]

let with_postgres server f =
  let* () = empty_schema server in
  let url =
    Uri.add_query_params' server
      [ ("options", "-c search_path=" ^ schema); ("application_name", schema) ]
  in
  current := Some url;
  let* store = get "open the store" (Store.open_url url) in
  Lwt.finalize
    (fun () -> f store)
    (fun () ->
      current := None;
      let* () = Store.close store in
      on_server server [ drop ])

let with_sqlite f =
  let path = Filename.temp_file "keystile-test" ".db" in
  Sys.remove path;
  let* store = get "open the store" (Store.open_file path) in
  Lwt.finalize
    (fun () -> f store)
    (fun () ->
      let+ () = Store.close store in
      List.iter
        (fun p -> if Sys.file_exists p then Sys.remove p)
        [ path; path ^ "-wal"; path ^ "-shm" ])

let with_store f =
  match postgres with Some url -> with_postgres url f | None -> with_sqlite f

let with_second_store store f =
  match !current with
  | None -> f store
  | Some url ->
      let* other = get "open again" (Store.open_url url) in
      Lwt.finalize (fun () -> f other) (fun () -> Store.close other)

let current_url () = !current

(* Until a write of this process waits for the write lock. *)
let wait_for_a_waiter url answer =
  let* c = Caqti_lwt_unix.connect url in
  let (module C : Caqti_lwt.CONNECTION) =
    match c with Ok c -> c | Error e -> failwith (Caqti_error.show e)
  in
  let rec wait n =
    let* r =
      C.find
        Caqti_request.Infix.(
          Caqti_type.(string ->! int)
            {|SELECT count(*) FROM pg_locks l
              JOIN pg_stat_activity a ON a.pid = l.pid
              WHERE l.locktype = 'advisory' AND NOT l.granted
                AND a.datname = current_database()
                AND a.application_name = ?|})
        schema
    in
    match r with
    | Ok k when k > 0 -> Lwt.return_unit
    | Ok _ when n = 0 || not (Lwt.is_sleeping answer) ->
        failwith "no write waits for the lock"
    | Ok _ ->
        let* () = Lwt_unix.sleep 0.01 in
        wait (n - 1)
    | Error e -> failwith (Caqti_error.show e)
  in
  Lwt.finalize (fun () -> wait 1000) C.disconnect

let while_locked store change f =
  with_second_store store @@ fun other ->
  let locked, is_locked = Lwt.wait () in
  let finish, finished = Lwt.wait () in
  let changed =
    get "the change"
      (Store.in_transaction other (fun c ->
           let* r = change c in
           Lwt.wakeup is_locked ();
           let+ () = finish in
           r))
  in
  let* () = Lwt.choose [ locked; changed ] in
  let answer = f () in
  let* () =
    Lwt.finalize
      (fun () ->
        match !current with
        | Some url -> wait_for_a_waiter url answer
        | None when Lwt.is_sleeping answer -> Lwt.return_unit
        | None -> failwith "the answer does not wait for the lock")
      (fun () ->
        Lwt.wakeup finished ();
        changed)
  in
  answer

let with_empty f =
  match postgres with
  | Some server ->
      let* () = empty_schema server in
      let url =
        Uri.add_query_param' server ("options", "-c search_path=" ^ schema)
      in
      Lwt.finalize
        (fun () -> f url ~open_store:(fun () -> Store.open_url url))
        (fun () -> on_server server [ drop ])
  | None ->
      let path = Filename.temp_file "keystile-test" ".db" in
      Sys.remove path;
      let uri =
        Uri.make ~scheme:"sqlite3" ~path ~query:[ ("create", [ "true" ]) ] ()
      in
      Lwt.finalize
        (fun () -> f uri ~open_store:(fun () -> Store.open_file path))
        (fun () ->
          List.iter
            (fun p -> if Sys.file_exists p then Sys.remove p)
            [ path; path ^ "-wal"; path ^ "-shm" ];
          Lwt.return_unit)
