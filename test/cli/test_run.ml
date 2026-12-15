(* keystile run against a stand-in for the Web API, ended by signals. *)

open Lwt.Syntax

let keystile = ref "keystile"

module Astring_contains = struct
  let contains s sub =
    let n = String.length sub in
    let rec go i =
      i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
    in
    go 0
end

(* The API: creates one session and records the requests, and the bodies of
   those that have one. *)
type api = { port : int; requests : string list ref; bodies : string list ref }

let read_request ?(bodies = ref []) ic =
  let* line = Lwt_io.read_line ic in
  let rec headers length =
    let* h = Lwt_io.read_line ic in
    let h = String.trim h in
    if h = "" then Lwt.return length
    else
      match String.index_opt h ':' with
      | Some i when String.lowercase_ascii (String.sub h 0 i) = "content-length"
        ->
          headers
            (int_of_string
               (String.trim (String.sub h (i + 1) (String.length h - i - 1))))
      | _ -> headers length
  in
  let* length = headers 0 in
  let+ body =
    if length = 0 then Lwt.return "" else Lwt_io.read ~count:length ic
  in
  if body <> "" then bodies := body :: !bodies;
  match String.split_on_char ' ' line with
  | meth :: path :: _ -> meth ^ " " ^ path
  | _ -> line

let respond oc status body =
  Lwt_io.write oc
    (Printf.sprintf
       "HTTP/1.1 %s\r\n\
        Content-Type: application/json\r\n\
        Content-Length: %d\r\n\
        Connection: close\r\n\
        \r\n\
        %s"
       status (String.length body) body)

let start_api ?(ca = "200 OK") ?(ca_delay = 0.) ?(revoke = "204 No Content") ()
    =
  let requests = ref [] and bodies = ref [] in
  let fd = Lwt_unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Lwt_unix.setsockopt fd Unix.SO_REUSEADDR true;
  let* () = Lwt_unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, 0)) in
  Lwt_unix.listen fd 8;
  let port =
    match Lwt_unix.getsockname fd with
    | Unix.ADDR_INET (_, p) -> p
    | Unix.ADDR_UNIX _ -> assert false
  in
  let handle client =
    let ic = Lwt_io.of_fd ~mode:Lwt_io.Input client
    and oc = Lwt_io.of_fd ~mode:Lwt_io.Output client in
    Lwt.finalize
      (fun () ->
        let* r = read_request ~bodies ic in
        requests := r :: !requests;
        let* () =
          match r with
          | "POST /api/v1/sessions" ->
              respond oc "201 Created"
                {|{"id":"s1","proxy_url":"http://ks_s_x@127.0.0.1:1"}|}
          | "GET /api/v1/ca.pem" ->
              let* () = Lwt_unix.sleep ca_delay in
              respond oc ca "pem"
          | "DELETE /api/v1/sessions/s1" ->
              respond oc revoke
                (if revoke = "204 No Content" then "" else {|{"message":"no"}|})
          | _ -> respond oc "404 Not Found" {|{"message":"not found"}|}
        in
        Lwt_io.flush oc)
      (fun () ->
        Lwt.catch (fun () -> Lwt_unix.close client) (fun _ -> Lwt.return_unit))
  in
  let rec loop () =
    let* client, _ = Lwt_unix.accept ~cloexec:true fd in
    Lwt.async (fun () -> handle client);
    loop ()
  in
  Lwt.async loop;
  Lwt.return { port; requests; bodies }

let rec rm_rf path =
  if Sys.file_exists path then
    if Sys.is_directory path then (
      Array.iter (fun f -> rm_rf (Filename.concat path f)) (Sys.readdir path);
      Unix.rmdir path)
    else Sys.remove path

let with_dir f =
  let dir = Filename.temp_file "keystile-run" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o700;
  Lwt.finalize (fun () -> f dir) (fun () -> Lwt.return (rm_rf dir))

let rec wait_for_file path tries =
  if Sys.file_exists path then Lwt.return_unit
  else if tries = 0 then Alcotest.failf "the command did not start"
  else
    let* () = Lwt_unix.sleep 0.05 in
    wait_for_file path (tries - 1)

let within seconds p =
  Lwt.pick
    [
      p;
      (let* () = Lwt_unix.sleep seconds in
       Alcotest.failf "still running after %.0f seconds" seconds);
    ]

(* Runs [script] under keystile run; [act pid started] runs once the script
   has written [started]. Returns keystile's exit status and the requests. *)
let run_script ~script ~act =
  let* api = start_api () in
  with_dir (fun dir ->
      let started = Filename.concat dir "started" in
      let env =
        Array.append
          (Array.of_list
             (List.filter
                (fun kv -> not (String.starts_with ~prefix:"KEYSTILE_" kv))
                (Array.to_list (Unix.environment ()))))
          [| "KEYSTILE_TOKEN=ks_run_test" |]
      in
      let argv =
        [|
          !keystile;
          "run";
          "--agent";
          "bot";
          "--vault";
          "main";
          "--endpoint";
          Printf.sprintf "http://127.0.0.1:%d" api.port;
          "--";
          "/bin/sh";
          "-c";
          script;
          "sh";
          started;
        |]
      in
      let pid =
        Unix.create_process_env !keystile argv env Unix.stdin Unix.stdout
          Unix.stderr
      in
      let* () = within 10. (wait_for_file started 200) in
      act pid;
      let+ _, status = within 10. (Lwt_unix.waitpid [] pid) in
      (status, List.rev !(api.requests)))

let show_status = function
  | Unix.WEXITED n -> Printf.sprintf "exited %d" n
  | Unix.WSIGNALED n -> Printf.sprintf "killed by %s" (Sys.signal_to_string n)
  | Unix.WSTOPPED n -> Printf.sprintf "stopped by %s" (Sys.signal_to_string n)

let check_run ~expected (status, requests) =
  Alcotest.(check string) "status" expected (show_status status);
  Alcotest.(check (list string))
    "requests"
    [
      "POST /api/v1/sessions";
      "GET /api/v1/ca.pem";
      "DELETE /api/v1/sessions/s1";
    ]
    requests

(* Runs keystile run with [args] to the end; returns the exit status, standard
   output and the requests. *)
let run_args ?endpoint ?(env = []) ?api ?stderr args =
  let* api = match api with Some a -> Lwt.return a | None -> start_api () in
  let replaced kv =
    List.exists
      (fun v ->
        match String.index_opt v '=' with
        | Some i -> String.starts_with ~prefix:(String.sub v 0 (i + 1)) kv
        | None -> false)
      env
  in
  let env =
    Array.append
      (Array.of_list
         (List.filter
            (fun kv ->
              not (String.starts_with ~prefix:"KEYSTILE_" kv || replaced kv))
            (Array.to_list (Unix.environment ()))))
      (Array.of_list ("KEYSTILE_TOKEN=ks_run_test" :: env))
  in
  let out, out_w = Unix.pipe ~cloexec:true () in
  let err, err_w =
    match stderr with
    | Some _ ->
        let r, w = Unix.pipe ~cloexec:true () in
        (Some r, w)
    | None -> (None, Unix.stderr)
  in
  let pid =
    Unix.create_process_env !keystile
      (Array.of_list
         ([
            !keystile;
            "run";
            "--endpoint";
            (match endpoint with
            | Some f -> f api.port
            | None -> Printf.sprintf "http://127.0.0.1:%d" api.port);
          ]
         @ args))
      env Unix.stdin out_w err_w
  in
  Unix.close out_w;
  let read fd =
    let ic = Lwt_io.of_unix_fd ~mode:Lwt_io.Input fd in
    let* s = within 10. (Lwt_io.read ic) in
    let+ () = Lwt_io.close ic in
    s
  in
  let* stdout =
    match (err, stderr) with
    | Some err, Some r ->
        Unix.close err_w;
        let+ o = read out and+ e = read err in
        r := e;
        o
    | _ -> read out
  in
  let+ _, status = within 10. (Lwt_unix.waitpid [] pid) in
  (status, stdout, List.rev !(api.requests), List.rev !(api.bodies))

let waits = {|touch "$1"; while :; do sleep 0.1; done|}

let signal_test name signal expected =
  Alcotest_lwt.test_case name `Quick (fun _ () ->
      let+ r =
        run_script ~script:waits ~act:(fun pid -> Unix.kill pid signal)
      in
      check_run ~expected r)

(* A signal to keystile run while it fetches the CA, after it has created
   the session: it revokes the session, and the command never runs. *)
let setup_signal_test name signal expected =
  Alcotest_lwt.test_case name `Quick (fun _ () ->
      let* api = start_api ~ca_delay:5. () in
      with_dir (fun dir ->
          let ran = Filename.concat dir "ran" in
          let env =
            Array.append
              (Array.of_list
                 (List.filter
                    (fun kv -> not (String.starts_with ~prefix:"KEYSTILE_" kv))
                    (Array.to_list (Unix.environment ()))))
              [| "KEYSTILE_TOKEN=ks_run_test" |]
          in
          let pid =
            Unix.create_process_env !keystile
              [|
                !keystile;
                "run";
                "--endpoint";
                Printf.sprintf "http://127.0.0.1:%d" api.port;
                "--";
                "/bin/sh";
                "-c";
                {|touch "$1"|};
                "sh";
                ran;
              |]
              env Unix.stdin Unix.stdout Unix.stderr
          in
          let rec fetching tries =
            if List.mem "GET /api/v1/ca.pem" !(api.requests) then
              Lwt.return_unit
            else if tries = 0 then Alcotest.failf "the CA was not fetched"
            else
              let* () = Lwt_unix.sleep 0.05 in
              fetching (tries - 1)
          in
          let* () = fetching 100 in
          Unix.kill pid signal;
          let+ _, status = within 4. (Lwt_unix.waitpid [] pid) in
          Alcotest.(check string) "status" expected (show_status status);
          Alcotest.(check bool) "the command ran" false (Sys.file_exists ran);
          Alcotest.(check (list string))
            "the session is revoked"
            [
              "POST /api/v1/sessions";
              "GET /api/v1/ca.pem";
              "DELETE /api/v1/sessions/s1";
            ]
            (List.rev !(api.requests))))

let tests =
  [
    Alcotest_lwt.test_case "the command's exit status" `Quick (fun _ () ->
        let+ r = run_script ~script:{|touch "$1"; exit 3|} ~act:(fun _ -> ()) in
        check_run ~expected:"exited 3" r);
    Alcotest_lwt.test_case "--print-env --json" `Quick (fun _ () ->
        let+ status, stdout, requests, _ =
          run_args [ "--print-env"; "--json" ]
        in
        Alcotest.(check string) "status" "exited 0" (show_status status);
        let j = Yojson.Safe.from_string stdout in
        let open Yojson.Safe.Util in
        Alcotest.(check bool) "ok" true (member "ok" j |> to_bool);
        let data = member "data" j in
        Alcotest.(check string)
          "session" "s1"
          (member "session_id" data |> to_string);
        Alcotest.(check string)
          "proxy" "http://ks_s_x@127.0.0.1:1"
          (member "env" data |> member "HTTPS_PROXY" |> to_string);
        (* nixpkgs' OpenSSL reads NIX_SSL_CERT_FILE first. *)
        let env k = member "env" data |> member k |> to_string in
        Alcotest.(check string)
          "NIX_SSL_CERT_FILE" (env "SSL_CERT_FILE") (env "NIX_SSL_CERT_FILE");
        Alcotest.(check (list string))
          "requests"
          [ "POST /api/v1/sessions"; "GET /api/v1/ca.pem" ]
          requests);
    Alcotest_lwt.test_case "--label goes into the session" `Quick (fun _ () ->
        let+ status, _, _, bodies =
          run_args [ "--print-env"; "--label"; "job-42"; "--ttl"; "600" ]
        in
        Alcotest.(check string) "status" "exited 0" (show_status status);
        Alcotest.(check (list string))
          "body"
          [ {|{"ttl_seconds":600,"label":"job-42"}|} ]
          bodies);
    Alcotest_lwt.test_case "KEYSTILE_ENDPOINT has no password" `Quick
      (fun _ () ->
        let+ status, stdout, _, _ =
          run_args
            ~endpoint:(Printf.sprintf "http://me:hunter2@127.0.0.1:%d")
            [ "--print-env"; "--json" ]
        in
        Alcotest.(check string) "status" "exited 0" (show_status status);
        let open Yojson.Safe.Util in
        let endpoint =
          Yojson.Safe.from_string stdout
          |> member "data" |> member "env" |> member "KEYSTILE_ENDPOINT"
          |> to_string
        in
        Alcotest.(check bool)
          "no password" false
          (Astring_contains.contains endpoint "hunter2"));
    Alcotest_lwt.test_case "NO_PROXY names the Web API's host" `Quick
      (fun _ () ->
        let no_proxy endpoint =
          let+ status, stdout, _, _ =
            run_args ~endpoint [ "--print-env"; "--json" ]
          in
          Alcotest.(check string) "status" "exited 0" (show_status status);
          let open Yojson.Safe.Util in
          let env =
            Yojson.Safe.from_string stdout |> member "data" |> member "env"
          in
          let v = env |> member "NO_PROXY" |> to_string in
          Alcotest.(check string)
            "no_proxy" v
            (env |> member "no_proxy" |> to_string);
          v
        in
        (* 0.0.0.0 reaches the fake API on 127.0.0.1, and is not loopback by
           name. *)
        let* other = no_proxy (Printf.sprintf "http://0.0.0.0:%d") in
        Alcotest.(check string)
          "another host" "localhost,127.0.0.1,::1,0.0.0.0" other;
        let+ loopback = no_proxy (Printf.sprintf "http://127.0.0.1:%d") in
        Alcotest.(check string)
          "loopback, once" "localhost,127.0.0.1,::1" loopback);
    Alcotest_lwt.test_case "the command gets no database URL" `Quick
      (fun _ () ->
        let+ status, stdout, _, _ =
          run_args
            ~env:[ "KEYSTILE_DATABASE_URL=postgresql://k:s3cret@db/k" ]
            [
              "--"; "/bin/sh"; "-c"; {|echo "[${KEYSTILE_DATABASE_URL-unset}]"|};
            ]
        in
        Alcotest.(check string) "status" "exited 0" (show_status status);
        Alcotest.(check string) "variable" "[unset]\n" stdout);
    Alcotest_lwt.test_case "a command that is not found gives 127" `Quick
      (fun _ () ->
        let+ status, stdout, requests, _ =
          run_args [ "--json"; "--"; "/nonexistent/keystile-test" ]
        in
        Alcotest.(check string) "status" "exited 127" (show_status status);
        Alcotest.(check string) "the command's standard output" "" stdout;
        Alcotest.(check (list string))
          "the session is revoked"
          [
            "POST /api/v1/sessions";
            "GET /api/v1/ca.pem";
            "DELETE /api/v1/sessions/s1";
          ]
          requests);
    Alcotest_lwt.test_case "a CA file that cannot be written" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let stderr = ref "" in
            let+ status, stdout, requests, _ =
              run_args ~stderr
                [
                  "--ca-file";
                  Filename.concat dir "missing/ca.pem";
                  "--";
                  "/bin/sh";
                  "-c";
                  "echo ran";
                ]
            in
            Alcotest.(check string) "status" "exited 125" (show_status status);
            Alcotest.(check string) "the command did not run" "" stdout;
            Alcotest.(check (list string))
              "the session is revoked"
              [
                "POST /api/v1/sessions";
                "GET /api/v1/ca.pem";
                "DELETE /api/v1/sessions/s1";
              ]
              requests;
            Alcotest.(check bool)
              "no revocation error" false
              (Astring_contains.contains !stderr "could not revoke")));
    Alcotest_lwt.test_case "a CA that cannot be fetched" `Quick (fun _ () ->
        let* api = start_api ~ca:"500 Internal Server Error" () in
        let+ status, _, requests, _ =
          run_args ~api [ "--"; "/bin/sh"; "-c"; "echo ran" ]
        in
        Alcotest.(check string) "status" "exited 125" (show_status status);
        Alcotest.(check (list string))
          "the session is revoked"
          [
            "POST /api/v1/sessions";
            "GET /api/v1/ca.pem";
            "DELETE /api/v1/sessions/s1";
          ]
          requests);
    Alcotest_lwt.test_case "a failed revocation keeps the first error" `Quick
      (fun _ () ->
        let* api =
          start_api ~ca:"500 Internal Server Error"
            ~revoke:"500 Internal Server Error" ()
        in
        let stderr = ref "" in
        let+ status, _, _, _ =
          run_args ~api ~stderr [ "--"; "/bin/sh"; "-c"; "echo ran" ]
        in
        Alcotest.(check string) "status" "exited 125" (show_status status);
        match String.split_on_char '\n' (String.trim !stderr) with
        | [ first; second ] ->
            Alcotest.(check bool)
              "the first error" false
              (Astring_contains.contains first "revoke");
            Alcotest.(check bool)
              "then the revocation" true
              (String.starts_with
                 ~prefix:"keystile: could not revoke the session" second)
        | lines ->
            Alcotest.failf "standard error: %S" (String.concat "\n" lines));
    Alcotest_lwt.test_case "a temporary directory that does not exist" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let+ status, stdout, requests, _ =
              run_args
                ~env:[ "TMPDIR=" ^ Filename.concat dir "missing" ]
                [ "--"; "/bin/sh"; "-c"; "echo ran" ]
            in
            Alcotest.(check string) "status" "exited 125" (show_status status);
            Alcotest.(check string) "the command did not run" "" stdout;
            Alcotest.(check (list string))
              "the session is revoked"
              [
                "POST /api/v1/sessions";
                "GET /api/v1/ca.pem";
                "DELETE /api/v1/sessions/s1";
              ]
              requests));
    setup_signal_test "SIGTERM before the command starts" Sys.sigterm
      "exited 143";
    setup_signal_test "SIGINT before the command starts" Sys.sigint "exited 130";
    signal_test "SIGTERM revokes the session" Sys.sigterm "exited 143";
    signal_test "SIGHUP revokes the session" Sys.sighup "exited 129";
    Alcotest_lwt.test_case "SIGINT to keystile alone waits for the command"
      `Quick (fun _ () ->
        let+ r =
          run_script ~script:{|touch "$1"; sleep 1; exit 5|} ~act:(fun pid ->
              Unix.kill pid Sys.sigint)
        in
        check_run ~expected:"exited 5" r);
    Alcotest_lwt.test_case "a command killed by SIGINT gives 130" `Quick
      (fun _ () ->
        let+ r =
          run_script ~script:{|touch "$1"; kill -INT $$; sleep 5|}
            ~act:(fun _ -> ())
        in
        check_run ~expected:"exited 130" r);
  ]

let wait_process pid = within 10. (Lwt_unix.waitpid [] pid)

let run_keystile args =
  let* _, status =
    Lwt_unix.waitpid []
      (Unix.create_process !keystile
         (Array.of_list (!keystile :: args))
         Unix.stdin Unix.stdout Unix.stderr)
  in
  Lwt.return (show_status status)

(* A running keystile server in [dir], initialized, on ports of its own. *)
type server = { pid : int; api : int; log : Lwt_io.input_channel }

let start_server ?(args = []) dir =
  let file name contents =
    let path = Filename.concat dir name in
    Out_channel.with_open_bin path (fun oc -> output_string oc contents);
    path
  in
  let master = file "master" "master password 1\n"
  and owner = file "owner" "owner password 1\n"
  and data = Filename.concat dir "data" in
  let* init =
    run_keystile
      [
        "init";
        "--data-dir";
        data;
        "--email";
        "owner@example.com";
        "--master-password-file";
        master;
        "--owner-password-file";
        owner;
      ]
  in
  Alcotest.(check string) "init" "exited 0" init;
  (* The Nix build sandbox has no trust store; any CA will do. *)
  let ca = Filename.concat dir "ca.pem" in
  let* exported = run_keystile [ "ca"; "--data-dir"; data; "-o"; ca ] in
  Alcotest.(check string) "ca" "exited 0" exported;
  let env =
    Array.append
      (Array.of_list
         (List.filter
            (fun kv ->
              not
                (String.starts_with ~prefix:"SSL_CERT_FILE=" kv
                || String.starts_with ~prefix:"NIX_SSL_CERT_FILE=" kv))
            (Array.to_list (Unix.environment ()))))
      [| "SSL_CERT_FILE=" ^ ca |]
  in
  let out, err = Unix.pipe ~cloexec:true () in
  let argv =
    [|
      !keystile;
      "server";
      "--data-dir";
      data;
      "--master-password-file";
      master;
      "--listen";
      "127.0.0.1:0";
      "--proxy-listen";
      "127.0.0.1:0";
    |]
  in
  let argv = Array.append argv (Array.of_list args) in
  let pid =
    Unix.create_process_env !keystile argv env Unix.stdin Unix.stdout err
  in
  Unix.close err;
  let log = Lwt_io.of_unix_fd ~mode:Lwt_io.Input out in
  let port_of line =
    match String.rindex_opt line ':' with
    | Some i ->
        int_of_string_opt
          (String.trim (String.sub line (i + 1) (String.length line - i - 1)))
    | None -> None
  in
  let rec ready ~api ~proxy seen =
    match (api, proxy) with
    | Some api, true -> Lwt.return { pid; api; log }
    | _ -> (
        let* line = Lwt_io.read_line_opt log in
        match line with
        | None ->
            Alcotest.failf "the server ended:\n%s"
              (String.concat "\n" (List.rev seen))
        | Some line when Astring_contains.contains line "API listening" ->
            ready ~api:(port_of line) ~proxy (line :: seen)
        | Some line when Astring_contains.contains line "proxy listening" ->
            ready ~api ~proxy:true (line :: seen)
        | Some line -> ready ~api ~proxy (line :: seen))
  in
  within 30. (ready ~api:None ~proxy:false [])

let stop_server server signal =
  Unix.kill server.pid signal;
  let* _, status = wait_process server.pid in
  let+ () = Lwt_io.close server.log in
  show_status status

(* keystile server, which a container runs as PID 1: no default action
   would stop it there, so it handles SIGTERM and SIGINT itself. *)
let server_signal_test name signal =
  Alcotest_lwt.test_case name `Quick (fun _ () ->
      with_dir (fun dir ->
          let* server = start_server dir in
          let+ status = stop_server server signal in
          Alcotest.(check string) "server" "exited 0" status))

(* One request to the Web API; returns the status and the body. *)
let http ~port ?(headers = []) meth path body =
  let* ic, oc =
    Lwt_io.open_connection (Unix.ADDR_INET (Unix.inet_addr_loopback, port))
  in
  let req =
    Printf.sprintf
      "%s %s HTTP/1.1\r\n\
       Host: 127.0.0.1\r\n\
       %sContent-Type: application/json\r\n\
       Content-Length: %d\r\n\
       Connection: close\r\n\
       \r\n\
       %s"
      meth path
      (String.concat ""
         (List.map (fun (k, v) -> k ^ ": " ^ v ^ "\r\n") headers))
      (String.length body) body
  in
  let* () = Lwt_io.write oc req in
  let* response = Lwt_io.read ic in
  let* () = Lwt_io.close ic in
  let+ () = Lwt.catch (fun () -> Lwt_io.close oc) (fun _ -> Lwt.return_unit) in
  let status =
    match String.split_on_char ' ' response with
    | _ :: code :: _ -> int_of_string code
    | _ -> 0
  in
  let body =
    let rec find i =
      if i + 4 > String.length response then ""
      else if String.sub response i 4 = "\r\n\r\n" then
        String.sub response (i + 4) (String.length response - i - 4)
      else find (i + 1)
    in
    find 0
  in
  (status, body)

let json_field k body =
  Yojson.Safe.Util.(member k (Yojson.Safe.from_string body) |> to_string)

(* A server with a vault (with [services], each a JSON object), an agent and a
   run token; then [command] under keystile run. Returns the exit status, the
   command's standard output and the tokens. *)
let under_run ?(services = []) ?(server_args = []) ?(run_args = [])
    ?(before = fun _ -> Lwt.return_unit) dir command =
  let* server = start_server ~args:server_args dir in
  (* Keep reading the log, so that the server never waits on it. *)
  Lwt.async (fun () ->
      Lwt.catch
        (fun () ->
          let rec drain () =
            let* l = Lwt_io.read_line_opt server.log in
            if l = None then Lwt.return_unit else drain ()
          in
          drain ())
        (fun _ -> Lwt.return_unit));
  let port = server.api in
  let call ?(token = "") meth path body =
    let+ status, body =
      http ~port
        ~headers:[ ("Authorization", "Bearer " ^ token) ]
        meth path body
    in
    if status >= 300 then Alcotest.failf "%s %s: %d %s" meth path status body;
    body
  in
  let* created =
    let+ status, body =
      http ~port
        ~headers:
          [
            ( "Authorization",
              "Basic "
              ^ Base64.encode_string "owner@example.com:owner password 1" );
          ]
        "POST" "/api/v1/tokens" {|{"name": "test"}|}
    in
    Alcotest.(check int) "token" 201 status;
    body
  in
  let token = json_field "token" created in
  let call = call ~token in
  let* _ = call "POST" "/api/v1/vaults" {|{"name": "main"}|} in
  let* () =
    Lwt_list.iter_s
      (fun sv -> Lwt.map ignore (call "POST" "/api/v1/vaults/main/services" sv))
      services
  in
  let* _ = call "POST" "/api/v1/agents" {|{"name": "bot"}|} in
  let* _ = call "PUT" "/api/v1/agents/bot/vaults/main" "" in
  let* run_token =
    Lwt.map (json_field "token")
      (call "POST" "/api/v1/run-tokens"
         {|{"name": "run", "agent": "bot", "vault": "main"}|})
  in
  let env =
    Array.append
      (Array.of_list
         (List.filter
            (fun kv ->
              not
                (List.exists
                   (fun p -> String.starts_with ~prefix:p kv)
                   [ "KEYSTILE_"; "HTTPS_PROXY="; "https_proxy=" ]))
            (Array.to_list (Unix.environment ()))))
      [| "KEYSTILE_TOKEN=" ^ run_token |]
  in
  let run run_args =
    let out, out_w = Unix.pipe ~cloexec:true () in
    let pid =
      Unix.create_process_env !keystile
        (Array.of_list
           ([
              !keystile;
              "run";
              "--endpoint";
              Printf.sprintf "http://127.0.0.1:%d" port;
            ]
           @ run_args @ ("--" :: command)))
        env Unix.stdin out_w Unix.stderr
    in
    Unix.close out_w;
    let ic = Lwt_io.of_unix_fd ~mode:Lwt_io.Input out in
    let* stdout = within 20. (Lwt_io.read ic) in
    let* () = Lwt_io.close ic in
    let+ _, status = wait_process pid in
    (show_status status, stdout)
  in
  let* () = before run in
  let* status, stdout = run run_args in
  let+ _ = stop_server server Sys.sigterm in
  (status, stdout, [ run_token; token ])

let checks stdout =
  let open Yojson.Safe.Util in
  let data = member "data" (Yojson.Safe.from_string stdout) in
  List.map
    (fun c -> (member "id" c |> to_string, member "status" c |> to_string))
    (member "checks" data |> to_list)

let check_field stdout id field =
  let open Yojson.Safe.Util in
  let data = member "data" (Yojson.Safe.from_string stdout) in
  match
    List.find_opt
      (fun c -> member "id" c |> to_string = id)
      (member "checks" data |> to_list)
  with
  | Some c -> ( match member field c with `String s -> s | _ -> "")
  | None -> Alcotest.failf "no check %s" id

let example_service =
  {|{"name": "example", "host": "api.example.com", "auth": {"type": "none"}}|}

(* A CA that is not keystile's, in PEM. *)
let other_ca dir =
  let ca = Result.get_ok (Keystile_ca.Ca.create ~now:(Ptime_clock.now ())) in
  let path = Filename.concat dir "other-ca.pem" in
  Out_channel.with_open_bin path (fun oc ->
      output_string oc (Keystile_ca.Ca.certificate_pem ca));
  (ca, path)

(* A Web API over HTTPS that sends [certificates], the leaf first. It creates
   sessions, serves [ca_pem] as keystile's CA, and answers anything else with
   a session. *)
let serve_https_api ?(ca_pem = "") (certificates, key) =
  let config =
    Result.get_ok
      (Tls.Config.server ~certificates:(`Single (certificates, key)) ())
  in
  let fd = Lwt_unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Lwt_unix.setsockopt fd Unix.SO_REUSEADDR true;
  let* () = Lwt_unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, 0)) in
  Lwt_unix.listen fd 8;
  let port =
    match Lwt_unix.getsockname fd with
    | Unix.ADDR_INET (_, p) -> p
    | Unix.ADDR_UNIX _ -> assert false
  in
  let handle client =
    Lwt.catch
      (fun () ->
        let* t = Tls_lwt.Unix.server_of_fd config client in
        let ic, oc = Tls_lwt.of_t t in
        let* request = read_request ic in
        let* () =
          respond oc "200 OK"
            (match request with
            | "POST /api/v1/sessions" ->
                {|{"id":"s1","proxy_url":"http://ks_sess_x@127.0.0.1:1"}|}
            | "GET /api/v1/ca.pem" -> ca_pem
            | _ ->
                {|{"vault":"main","agent":"bot","unmatched_host_policy":"deny","expires_at":"2030-01-01T00:00:00Z","services":[{"name":"example","host":"api.example.com","port":null}]}|})
        in
        Lwt_io.close oc)
      (fun _ ->
        Lwt.catch (fun () -> Lwt_unix.close client) (fun _ -> Lwt.return_unit))
  in
  let rec loop () =
    let* client, _ = Lwt_unix.accept ~cloexec:true fd in
    Lwt.async (fun () -> handle client);
    loop ()
  in
  Lwt.async loop;
  Lwt.return port

(* The same, with a certificate from [ca] for [host], a name or an IP
   address. *)
let start_https_api ?ca_pem ?(host = "localhost") ca =
  let cert, key =
    Result.get_ok (Keystile_ca.Ca.leaf ca ~now:(Ptime_clock.now ()) host)
  in
  serve_https_api ?ca_pem ([ cert ], key)

(* A chain like a public CA's: a root, an intermediate CA that it signs, and a
   certificate for localhost from the intermediate. Returns the file with the
   root alone, and the leaf and the intermediate with the leaf's key, as a
   server sends them. *)
let public_chain dir =
  let open X509 in
  let now = Ptime_clock.now () in
  let span d = Ptime.Span.of_int_s (d * 86400) in
  let from = Option.get (Ptime.sub_span now (span 1))
  and until = Option.get (Ptime.add_span now (span 30)) in
  let dn cn =
    [
      Distinguished_name.Relative_distinguished_name.singleton
        (Distinguished_name.CN (Distinguished_name.Common_name.v cn));
    ]
  in
  let sign ~issuer ~issuer_key ~subject key extensions =
    let csr = Result.get_ok (Signing_request.create subject key) in
    Result.get_ok
      (Signing_request.sign csr ~valid_from:from ~valid_until:until ~extensions
         issuer_key issuer)
  in
  let ids key extensions =
    Extension.(
      extensions
      |> add Subject_key_id (false, Public_key.id (Private_key.public key)))
  in
  let ca_extensions key pathlen =
    ids key
      Extension.(
        empty
        |> add Basic_constraints (true, (true, pathlen))
        |> add Key_usage (true, [ `Key_cert_sign; `CRL_sign ]))
  in
  let root_key = Private_key.generate `P256
  and mid_key = Private_key.generate `P256
  and leaf_key = Private_key.generate `P256 in
  let root_dn = dn "Test Root" and mid_dn = dn "Test Intermediate" in
  let root =
    sign ~issuer:root_dn ~issuer_key:root_key ~subject:root_dn root_key
      (ca_extensions root_key None)
  in
  let authority key =
    Extension.add Authority_key_id
      ( false,
        (Some (Public_key.id (Private_key.public key)), General_name.empty, None)
      )
  in
  let mid =
    sign ~issuer:root_dn ~issuer_key:root_key ~subject:mid_dn mid_key
      (authority root_key (ca_extensions mid_key (Some 0)))
  in
  let leaf =
    sign ~issuer:mid_dn ~issuer_key:mid_key ~subject:(dn "localhost") leaf_key
      (authority mid_key
         (ids leaf_key
            Extension.(
              empty
              |> add Basic_constraints (true, (false, None))
              |> add Key_usage (true, [ `Digital_signature ])
              |> add Ext_key_usage (false, [ `Server_auth ])
              |> add Subject_alt_name
                   (false, General_name.(singleton DNS [ "localhost" ])))))
  in
  let path = Filename.concat dir "root.pem" in
  Out_channel.with_open_bin path (fun oc ->
      output_string oc (Certificate.encode_pem root));
  (path, ([ leaf; mid ], leaf_key))

(* keystile [args] (doctor --agent --json by default) with [env] added to
   this one, without the keystile and trust variables; returns its standard
   output. *)
let doctor_with ?(args = [ "doctor"; "--agent"; "--json" ]) env =
  let env =
    Array.append
      (Array.of_list
         (List.filter
            (fun kv ->
              not
                (List.exists
                   (fun p -> String.starts_with ~prefix:p kv)
                   [
                     "KEYSTILE_";
                     "HTTPS_PROXY=";
                     "https_proxy=";
                     "SSL_CERT_FILE=";
                     "NIX_SSL_CERT_FILE=";
                   ]))
            (Array.to_list (Unix.environment ()))))
      (Array.of_list env)
  in
  let out, out_w = Unix.pipe ~cloexec:true () in
  let pid =
    Unix.create_process_env !keystile
      (Array.of_list (!keystile :: args))
      env Unix.stdin out_w Unix.stderr
  in
  Unix.close out_w;
  let ic = Lwt_io.of_unix_fd ~mode:Lwt_io.Input out in
  let* stdout = within 20. (Lwt_io.read ic) in
  let* () = Lwt_io.close ic in
  let+ _ = wait_process pid in
  stdout

let doctor_tests =
  [
    Alcotest_lwt.test_case "keystile doctor under keystile run" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let+ status, stdout, tokens =
              under_run ~services:[ example_service ] dir
                [ !keystile; "doctor"; "--json" ]
            in
            Alcotest.(check string) "status" "exited 0" status;
            Alcotest.(check (list (pair string string)))
              "checks"
              [
                ("environment", "pass");
                ("proxy", "pass");
                ("session", "pass");
                ("proposals", "pass");
                ("ca", "pass");
                ("tls", "pass");
              ]
              (checks stdout);
            Alcotest.(check bool)
              "where to propose" true
              (Astring_contains.contains
                 (check_field stdout "proposals" "message")
                 "/api/v1/session/proposals");
            (* The hosts that the session reaches, without the token. *)
            Alcotest.(check bool)
              "hosts" true
              (Astring_contains.contains
                 (check_field stdout "session" "message")
                 "1 service (api.example.com:443)");
            List.iter
              (fun secret ->
                Alcotest.(check bool)
                  "no token" false
                  (Astring_contains.contains stdout secret))
              ("ks_sess_" :: tokens)));
    Alcotest_lwt.test_case "doctor proposes at KEYSTILE_ENDPOINT" `Quick
      (fun _ () ->
        (* proposals_url comes from --public-url, which the agent may not
           reach; doctor shows the address that the agent reaches. *)
        with_dir (fun dir ->
            let+ status, stdout, _ =
              under_run
                ~server_args:[ "--public-url"; "http://keystile-public.test:9" ]
                dir
                [
                  "/bin/sh";
                  "-c";
                  {|printf '%s\n' "$KEYSTILE_ENDPOINT"; exec "$1" doctor --json|};
                  "sh";
                  !keystile;
                ]
            in
            Alcotest.(check string) "status" "exited 0" status;
            let endpoint, json =
              match String.index_opt stdout '\n' with
              | Some i ->
                  ( String.sub stdout 0 i,
                    String.sub stdout (i + 1) (String.length stdout - i - 1) )
              | None -> Alcotest.failf "no endpoint in %S" stdout
            in
            let message = check_field json "proposals" "message" in
            Alcotest.(check (pair string string))
              "proposals" ("proposals", "pass")
              (List.nth (checks json) 3);
            Alcotest.(check string)
              "message"
              ("the vault takes proposals at " ^ endpoint
             ^ "/api/v1/session/proposals")
              message;
            Alcotest.(check bool)
              "not --public-url" false
              (Astring_contains.contains message "keystile-public.test")));
    Alcotest_lwt.test_case "a deny vault without services warns" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let+ status, stdout, _ =
              under_run dir [ !keystile; "doctor"; "--json" ]
            in
            Alcotest.(check string) "status" "exited 0" status;
            Alcotest.(check (pair string string))
              "session" ("session", "warn")
              (List.nth (checks stdout) 2);
            Alcotest.(check bool)
              "fix" true
              (Astring_contains.contains
                 (check_field stdout "session" "fix")
                 "add a service")));
    Alcotest_lwt.test_case "another CA in SSL_CERT_FILE fails" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let _, other = other_ca dir in
            let+ status, stdout, _ =
              under_run ~services:[ example_service ] dir
                [
                  "/bin/sh";
                  "-c";
                  {|SSL_CERT_FILE=$1 exec "$2" doctor --json|};
                  "sh";
                  other;
                  !keystile;
                ]
            in
            Alcotest.(check string) "status" "exited 3" status;
            Alcotest.(check (pair string string))
              "ca" ("ca", "fail")
              (List.nth (checks stdout) 4)));
    Alcotest_lwt.test_case "an HTTPS Web API under keystile run" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let api_ca, api_ca_file = other_ca dir in
            let keystile_ca =
              Result.get_ok (Keystile_ca.Ca.create ~now:(Ptime_clock.now ()))
            in
            let* port =
              start_https_api
                ~ca_pem:(Keystile_ca.Ca.certificate_pem keystile_ca)
                api_ca
            in
            (* keystile run trusts the Web API through SSL_CERT_FILE; the
               command gets keystile's CA there instead. *)
            let under_run script =
              doctor_with
                ~args:
                  [
                    "run";
                    "--endpoint";
                    Printf.sprintf "https://localhost:%d" port;
                    "--";
                    "/bin/sh";
                    "-c";
                    script;
                    "sh";
                    !keystile;
                  ]
                [ "KEYSTILE_TOKEN=ks_run_test"; "SSL_CERT_FILE=" ^ api_ca_file ]
            in
            let* trusted = under_run {|exec "$1" doctor --json|} in
            Alcotest.(check (pair string string))
              "with the trust keystile run started with" ("session", "pass")
              (List.nth (checks trusted) 2);
            let* wrong =
              under_run
                {|KEYSTILE_ENDPOINT_CA_FILE=$SSL_CERT_FILE exec "$1" doctor --json|}
            in
            Alcotest.(check bool)
              "another trust" true
              (Astring_contains.contains
                 (check_field wrong "session" "fix")
                 "KEYSTILE_ENDPOINT_CA_FILE");
            let+ not_trusted =
              under_run
                {|unset KEYSTILE_ENDPOINT_CA_FILE; exec "$1" doctor --json|}
            in
            Alcotest.(check (pair string string))
              "without it" ("session", "fail")
              (List.nth (checks not_trusted) 2);
            let fix = check_field not_trusted "session" "fix" in
            Alcotest.(check bool)
              "asks a person" true
              (Astring_contains.contains fix "cannot be checked from here");
            Alcotest.(check bool)
              "not KEYSTILE_ENDPOINT" false
              (Astring_contains.contains fix "KEYSTILE_ENDPOINT")));
    Alcotest_lwt.test_case "an HTTPS Web API at an IP address" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let api_ca, api_ca_file = other_ca dir in
            (* The certificate names 127.0.0.1 only, as an IP address. *)
            let keystile_ca =
              Result.get_ok (Keystile_ca.Ca.create ~now:(Ptime_clock.now ()))
            in
            let* port =
              start_https_api ~host:"127.0.0.1"
                ~ca_pem:(Keystile_ca.Ca.certificate_pem keystile_ca)
                api_ca
            in
            let+ stdout =
              doctor_with
                ~args:
                  [
                    "run";
                    "--endpoint";
                    Printf.sprintf "https://127.0.0.1:%d" port;
                    "--";
                    "/bin/sh";
                    "-c";
                    {|exec "$1" doctor --json|};
                    "sh";
                    !keystile;
                  ]
                [ "KEYSTILE_TOKEN=ks_run_test"; "SSL_CERT_FILE=" ^ api_ca_file ]
            in
            (* keystile run created the session, and doctor checked it. *)
            Alcotest.(check (pair string string))
              "session" ("session", "pass")
              (List.nth (checks stdout) 2)));
  ]
  @ List.map
      (fun other ->
        Alcotest_lwt.test_case
          ("an IP address that the certificate does not name: " ^ other) `Quick
          (fun _ () ->
            with_dir (fun dir ->
                let api_ca, api_ca_file = other_ca dir in
                (* A certificate from a trusted CA, for another host. *)
                let* port = start_https_api ~host:other api_ca in
                let endpoint = Printf.sprintf "https://127.0.0.1:%d" port in
                (* keystile run creates no session, so the
                   command never starts. *)
                let* run =
                  doctor_with
                    ~args:
                      [ "run"; "--endpoint"; endpoint; "--"; "echo"; "started" ]
                    [
                      "KEYSTILE_TOKEN=ks_run_test";
                      "SSL_CERT_FILE=" ^ api_ca_file;
                    ]
                in
                Alcotest.(check string) "keystile run" "" run;
                (* doctor, with the trust that keystile run passes. *)
                let+ doctor =
                  doctor_with
                    [
                      "HTTPS_PROXY=http://ks_sess_x@127.0.0.1:9";
                      "KEYSTILE_ENDPOINT=" ^ endpoint;
                      "KEYSTILE_ENDPOINT_CA_FILE=" ^ api_ca_file;
                    ]
                in
                Alcotest.(check (pair string string))
                  "doctor" ("session", "fail")
                  (List.nth (checks doctor) 2))))
      [ "127.0.0.2"; "localhost" ]

(* keystile run against an HTTPS Web API whose certificate comes from a CA
   like a public one, trusted through [env]; returns what the command
   printed. *)
let run_against_public_chain ~env =
  with_dir (fun dir ->
      let root, chain = public_chain dir in
      let _, other = other_ca dir in
      let keystile_ca =
        Result.get_ok (Keystile_ca.Ca.create ~now:(Ptime_clock.now ()))
      in
      let* port =
        serve_https_api
          ~ca_pem:(Keystile_ca.Ca.certificate_pem keystile_ca)
          chain
      in
      doctor_with
        ~args:
          [
            "run";
            "--endpoint";
            Printf.sprintf "https://localhost:%d" port;
            "--";
            "/bin/sh";
            "-c";
            {|exec "$1" doctor --json|};
            "sh";
            !keystile;
          ]
        ("KEYSTILE_TOKEN=ks_run_test" :: env ~root ~other))

let public_ca_tests =
  [
    Alcotest_lwt.test_case "a chain through an intermediate CA" `Quick
      (fun _ () ->
        (* keystile run creates the session with the root alone trusted, and
           doctor checks it with the trust that keystile run passes. *)
        let+ stdout =
          run_against_public_chain ~env:(fun ~root ~other:_ ->
              [ "SSL_CERT_FILE=" ^ root ])
        in
        Alcotest.(check (pair string string))
          "session" ("session", "pass")
          (List.nth (checks stdout) 2));
    Alcotest_lwt.test_case "SSL_CERT_FILE before NIX_SSL_CERT_FILE" `Quick
      (fun _ () ->
        let+ stdout =
          run_against_public_chain ~env:(fun ~root ~other ->
              [ "SSL_CERT_FILE=" ^ root; "NIX_SSL_CERT_FILE=" ^ other ])
        in
        Alcotest.(check (pair string string))
          "session" ("session", "pass")
          (List.nth (checks stdout) 2));
    Alcotest_lwt.test_case "NIX_SSL_CERT_FILE without SSL_CERT_FILE" `Quick
      (fun _ () ->
        let+ stdout =
          run_against_public_chain ~env:(fun ~root ~other:_ ->
              [ "NIX_SSL_CERT_FILE=" ^ root ])
        in
        Alcotest.(check (pair string string))
          "session" ("session", "pass")
          (List.nth (checks stdout) 2));
  ]

(* The code and the message of a --json failure. *)
let json_error stdout =
  let open Yojson.Safe.Util in
  let e = member "error" (Yojson.Safe.from_string stdout) in
  (member "code" e |> to_string, member "message" e |> to_string)

let one_line what m =
  Alcotest.(check bool)
    (what ^ " in one line: " ^ m)
    false (String.contains m '\n')

let failure_tests =
  [
    Alcotest_lwt.test_case "a certificate for another host" `Quick (fun _ () ->
        with_dir (fun dir ->
            let api_ca, api_ca_file = other_ca dir in
            let* port = start_https_api ~host:"other.example" api_ca in
            let+ stdout =
              doctor_with
                ~args:
                  [
                    "run-token";
                    "list";
                    "--json";
                    "--endpoint";
                    Printf.sprintf "https://localhost:%d" port;
                  ]
                [ "KEYSTILE_TOKEN=ks_api_x"; "SSL_CERT_FILE=" ^ api_ca_file ]
            in
            let code, message = json_error stdout in
            Alcotest.(check string) "code" "unreachable" code;
            one_line "the message" message;
            Alcotest.(check bool)
              "authentication failure" true
              (Astring_contains.contains message
                 "authentication failure: the certificate does not name \
                  localhost")));
    Alcotest_lwt.test_case "SSL_CERT_FILE that does not exist" `Quick
      (fun _ () ->
        with_dir (fun dir ->
            let+ stdout =
              doctor_with
                ~args:
                  [
                    "run-token";
                    "list";
                    "--json";
                    "--endpoint";
                    "https://localhost:9";
                  ]
                [
                  "KEYSTILE_TOKEN=ks_api_x";
                  "SSL_CERT_FILE=" ^ Filename.concat dir "missing.pem";
                ]
            in
            let code, message = json_error stdout in
            Alcotest.(check string) "code" "unreachable" code;
            one_line "the message" message;
            Alcotest.(check bool)
              "no report to ca-certs" false
              (Astring_contains.contains message "Please report")));
    Alcotest_lwt.test_case "an empty SSL_CERT_FILE" `Quick (fun _ () ->
        with_dir (fun dir ->
            let root, _ = public_chain dir in
            let+ stdout =
              doctor_with
                ~args:
                  [
                    "run-token";
                    "list";
                    "--json";
                    "--endpoint";
                    "https://localhost:9";
                  ]
                [
                  "KEYSTILE_TOKEN=ks_api_x";
                  "SSL_CERT_FILE=";
                  "NIX_SSL_CERT_FILE=" ^ root;
                ]
            in
            let code, message = json_error stdout in
            Alcotest.(check string) "code" "unreachable" code;
            Alcotest.(check bool)
              "says so" true
              (Astring_contains.contains message "SSL_CERT_FILE is empty")));
    Alcotest_lwt.test_case "authentication in the endpoint's path" `Quick
      (fun _ () ->
        (* No answer at all: the fix is not about the trust, whatever the
           endpoint's path says. *)
        let+ stdout =
          doctor_with
            [
              "HTTPS_PROXY=http://ks_sess_x@127.0.0.1:9";
              "KEYSTILE_ENDPOINT=https://localhost:9/authentication";
            ]
        in
        let fix = check_field stdout "session" "fix" in
        Alcotest.(check bool)
          ("not about the trust: " ^ fix)
          true
          (String.starts_with ~prefix:"set KEYSTILE_ENDPOINT" fix));
    Alcotest_lwt.test_case "failed starts leave no sessions" `Quick (fun _ () ->
        with_dir (fun dir ->
            (* More failures than the default --max-sessions-per-agent (10). *)
            let failed run =
              Lwt_list.iter_s
                (fun _ ->
                  let+ status, stdout =
                    run [ "--ca-file"; Filename.concat dir "missing/ca.pem" ]
                  in
                  Alcotest.(check string) "failed" "exited 125" status;
                  Alcotest.(check string) "did not run" "" stdout)
                (List.init 11 Fun.id)
            in
            let+ status, stdout, _ =
              under_run ~before:failed dir [ "/bin/sh"; "-c"; "echo ran" ]
            in
            Alcotest.(check string) "status" "exited 0" status;
            Alcotest.(check string) "ran" "ran\n" stdout));
  ]

(* A Web API over HTTP at [::1] that records the Host header of each
   request; None when this machine has no IPv6 loopback. *)
let start_ipv6_api () =
  let hosts = ref [] in
  let fd = Lwt_unix.socket ~cloexec:true Unix.PF_INET6 Unix.SOCK_STREAM 0 in
  Lwt.catch
    (fun () ->
      let* () =
        Lwt_unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_of_string "::1", 0))
      in
      Lwt_unix.listen fd 8;
      let port =
        match Lwt_unix.getsockname fd with
        | Unix.ADDR_INET (_, p) -> p
        | Unix.ADDR_UNIX _ -> assert false
      in
      let handle client =
        let ic = Lwt_io.of_fd ~mode:Lwt_io.Input client
        and oc = Lwt_io.of_fd ~mode:Lwt_io.Output client in
        Lwt.finalize
          (fun () ->
            let* _ = Lwt_io.read_line ic in
            let rec headers () =
              let* h = Lwt_io.read_line ic in
              let h = String.trim h in
              if h = "" then Lwt.return_unit
              else (
                (match String.index_opt h ':' with
                | Some i when String.lowercase_ascii (String.sub h 0 i) = "host"
                  ->
                    hosts :=
                      String.trim
                        (String.sub h (i + 1) (String.length h - i - 1))
                      :: !hosts
                | _ -> ());
                headers ())
            in
            let* () = headers () in
            let* () = respond oc "200 OK" {|{"items":[]}|} in
            Lwt_io.flush oc)
          (fun () ->
            Lwt.catch
              (fun () -> Lwt_unix.close client)
              (fun _ -> Lwt.return_unit))
      in
      let rec loop () =
        let* client, _ = Lwt_unix.accept ~cloexec:true fd in
        Lwt.async (fun () -> handle client);
        loop ()
      in
      Lwt.async loop;
      Lwt.return (Some (port, hosts)))
    (fun _ ->
      let+ () = Lwt_unix.close fd in
      None)

let ipv6_tests =
  [
    Alcotest_lwt.test_case "an IPv6 endpoint's Host header" `Quick (fun _ () ->
        let* api = start_ipv6_api () in
        match api with
        | None -> Alcotest.skip ()
        | Some (port, hosts) ->
            let+ _ =
              doctor_with
                ~args:
                  [
                    "run-token";
                    "list";
                    "--json";
                    "--endpoint";
                    Printf.sprintf "http://[::1]:%d" port;
                  ]
                [ "KEYSTILE_TOKEN=ks_api_x" ]
            in
            Alcotest.(check (list string))
              "Host"
              [ Printf.sprintf "[::1]:%d" port ]
              !hosts);
  ]

let server_tests =
  [
    server_signal_test "SIGTERM stops the server cleanly" Sys.sigterm;
    server_signal_test "SIGINT stops the server cleanly" Sys.sigint;
  ]

(* The proxy URL that keystile run gives the command, and --print-env. *)
let proxy_address_tests =
  let https_proxy ?server_args ?run_args command =
    with_dir (fun dir ->
        let+ status, stdout, _ = under_run ?server_args ?run_args dir command in
        Alcotest.(check string) "status" "exited 0" status;
        stdout)
  in
  let echo = [ "/bin/sh"; "-c"; {|printf %s "$HTTPS_PROXY"|} ] in
  let host_of url =
    match String.rindex_opt url '@' with
    | Some i -> String.sub url (i + 1) (String.length url - i - 1)
    | None -> Alcotest.failf "no @ in %s" url
  in
  let refused args =
    let+ status = run_keystile ("server" :: args) in
    Alcotest.(check string) (String.concat " " args) "exited 2" status
  in
  [
    Alcotest_lwt.test_case "without --proxy-public-address" `Quick (fun _ () ->
        let+ url = https_proxy echo in
        Alcotest.(check bool)
          url true
          (String.starts_with ~prefix:"127.0.0.1:" (host_of url)));
    Alcotest_lwt.test_case "with --proxy-public-address" `Quick (fun _ () ->
        let+ url =
          https_proxy
            ~server_args:[ "--proxy-public-address"; "keystile:14322" ]
            echo
        in
        Alcotest.(check string) "host" "keystile:14322" (host_of url));
    Alcotest_lwt.test_case "an IPv6 address, with --print-env" `Quick
      (fun _ () ->
        let+ stdout =
          https_proxy
            ~server_args:[ "--proxy-public-address"; "[fd00::1]:14322" ]
            ~run_args:[ "--print-env"; "--json" ]
            []
        in
        let open Yojson.Safe.Util in
        let url =
          Yojson.Safe.from_string stdout
          |> member "data" |> member "env" |> member "HTTPS_PROXY" |> to_string
        in
        Alcotest.(check string) "host" "[fd00::1]:14322" (host_of url));
    Alcotest_lwt.test_case "invalid values are refused" `Quick (fun _ () ->
        Lwt_list.iter_s
          (fun v -> refused [ "--proxy-public-address"; v ])
          [
            "keystile";
            "0.0.0.0:14322";
            "[::]:14322";
            "keystile:0";
            "http://keystile:14322";
            "fd00::1";
          ]);
  ]

let () =
  keystile := Sys.argv.(1);
  Lwt_main.run
    (Alcotest_lwt.run
       ~argv:[| Sys.argv.(0) |]
       "keystile run"
       [
         ("signals", tests);
         ("server", server_tests);
         ("doctor", doctor_tests);
         ("public CA", public_ca_tests);
         ("failures", failure_tests);
         ("IPv6", ipv6_tests);
         ("proxy address", proxy_address_tests);
       ])
