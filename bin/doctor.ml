(* keystile doctor: checks the setup of an agent under keystile run, or of the
   server, and says how to fix what is wrong. It changes nothing, and prints
   no secret: tokens appear as their kind only. *)

open Lwt.Syntax
module Server = Keystile_server.Server
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto

type status = Pass | Warn | Fail | Skip

type check = {
  id : string;
  status : status;
  message : string;
  fix : string option;
}

let check ?fix id status message = { id; status; message; fix }

let status_string = function
  | Pass -> "pass"
  | Warn -> "warn"
  | Fail -> "fail"
  | Skip -> "skip"

let check_json c =
  `Assoc
    ([
       ("id", `String c.id);
       ("status", `String (status_string c.status));
       ("message", `String c.message);
     ]
    @ match c.fix with Some f -> [ ("fix", `String f) ] | None -> [])

let print_human checks =
  List.iter
    (fun c ->
      let label =
        match c.status with
        | Pass -> "ok  "
        | Warn -> "warn"
        | Fail -> "FAIL"
        | Skip -> "skip"
      in
      Printf.printf "%s  %-16s %s\n" label c.id c.message;
      Option.iter (Printf.printf "      %-16s fix: %s\n" "") c.fix)
    checks

let count status checks =
  List.length (List.filter (fun c -> c.status = status) checks)

let data side checks =
  `Assoc
    [
      ("side", `String side);
      ("failed", `Int (count Fail checks));
      ("warnings", `Int (count Warn checks));
      ("checks", `List (List.map check_json checks));
    ]

let timeout = 5.

let with_timeout p =
  Lwt.catch
    (fun () -> Lwt_unix.with_timeout timeout p)
    (function
      | Lwt_unix.Timeout -> Lwt.return (Error "no answer in 5 seconds")
      | Unix.Unix_error (e, _, _) -> Lwt.return (Error (Unix.error_message e))
      | e -> Lwt.return (Error (Printexc.to_string e)))

(* A call to the Web API that gives up after [timeout]. *)
let timed_call call meth path =
  let+ r = with_timeout (fun () -> Lwt.map Result.ok (call meth path None)) in
  match r with Ok r -> r | Error e -> Error (Output.failure "unreachable" e)

(* Raises on failure, as Lwt_unix.connect does. *)
let tcp_connect addr =
  let fd =
    Lwt_unix.socket ~cloexec:true
      (Unix.domain_of_sockaddr addr)
      Unix.SOCK_STREAM 0
  in
  Lwt.catch
    (fun () ->
      let+ () = Lwt_unix.connect fd addr in
      fd)
    (fun e ->
      let* () =
        Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit)
      in
      Lwt.reraise e)

let resolve host port =
  let+ addrs =
    Lwt_unix.getaddrinfo host (string_of_int port)
      [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
  in
  match addrs with
  | a :: _ -> Ok a.Unix.ai_addr
  | [] -> Error (Printf.sprintf "cannot resolve %s" host)

let close fd =
  Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit)

(* The agent's side *)

(* The pages of the website that the fixes link to. test/docs/test_site.ml
   reads each page under Keystile.docs in bin/ and checks that it and its anchor
   are in site/. *)
let page_backups = Keystile.docs ^ "deploy/backups-and-upgrades/#backups"
let page_master_password = Keystile.docs ^ "deploy/master-password/"
let page_network = Keystile.docs ^ "deploy/network/"
let page_oidc = Keystile.docs ^ "deploy/openid-connect/"
let page_paths = Keystile.docs ^ "how-it-works/services/#hosts-and-paths"

(* The session token, the user of the proxy URL. *)
let session_token proxy_url =
  match Uri.user (Uri.of_string proxy_url) with
  | Some t when Crypto.token_kind t = Some Crypto.Proxy_session -> Some t
  | _ -> None

let proxy_url () =
  List.find_map
    (fun n ->
      match Sys.getenv_opt n with Some v when v <> "" -> Some v | _ -> None)
    [ "HTTPS_PROXY"; "https_proxy" ]

let is_agent () =
  match proxy_url () with
  | Some u -> Option.is_some (session_token u)
  | None -> false

(* Reads the status line and headers of the proxy's answer to CONNECT, a byte
   at a time, so that nothing of the TLS handshake is read with them. *)
let read_head fd =
  let b = Bytes.create 1 and buf = Buffer.create 256 in
  let rec go () =
    if Buffer.length buf > 16384 then Lwt.return (Buffer.contents buf)
    else
      let* n = Lwt_unix.read fd b 0 1 in
      if n = 0 then Lwt.return (Buffer.contents buf)
      else (
        Buffer.add_char buf (Bytes.get b 0);
        let s = Buffer.contents buf in
        if String.ends_with ~suffix:"\r\n\r\n" s then Lwt.return s else go ())
  in
  go ()

(* CONNECTs to [host] through the proxy and does the TLS handshake with
   [authenticator], then closes the connection without sending a request:
   nothing reaches the upstream, and no credential is added. *)
let tls_through_proxy ~proxy ~token ~authenticator host port =
  let* addr =
    resolve
      (Uri.host_with_default ~default:"127.0.0.1" proxy)
      (Option.value (Uri.port proxy) ~default:80)
  in
  match addr with
  | Error e -> Lwt.return (Error e)
  | Ok addr ->
      let* fd = tcp_connect addr in
      Lwt.finalize
        (fun () ->
          let target = Printf.sprintf "%s:%d" host port in
          let req =
            Printf.sprintf
              "CONNECT %s HTTP/1.1\r\n\
               Host: %s\r\n\
               Proxy-Authorization: Basic %s\r\n\
               \r\n"
              target target
              (Base64.encode_string (token ^ ":"))
          in
          let* _ = Lwt_unix.write_string fd req 0 (String.length req) in
          let* head = read_head fd in
          match String.split_on_char ' ' head with
          | _ :: "200" :: _ -> (
              match
                Keystile_http_client.Client_tls.config ~authenticator ()
              with
              | Error (`Msg m) -> Lwt.return (Error m)
              | Ok config ->
                  let host_name =
                    Result.to_option
                      (Result.bind
                         (Domain_name.of_string host)
                         Domain_name.host)
                  in
                  Lwt.catch
                    (fun () ->
                      let* t =
                        Tls_lwt.Unix.client_of_fd config ?host:host_name fd
                      in
                      let+ () = Tls_lwt.Unix.close t in
                      Ok ())
                    (function
                      | Tls_lwt.Tls_failure f ->
                          Lwt.return (Error (Tls.Engine.string_of_failure f))
                      | e -> Lwt.reraise e))
          | _ :: code :: _ ->
              Lwt.return (Error ("the proxy answered CONNECT with " ^ code))
          | _ -> Lwt.return (Error "the proxy did not answer CONNECT"))
        (fun () -> close fd)

(* The trust that keystile run started with, for an HTTPS Web API: under
   keystile run, SSL_CERT_FILE trusts only keystile's CA. *)
let endpoint_ca_file ~endpoint =
  match Sys.getenv_opt "KEYSTILE_ENDPOINT_CA_FILE" with
  | Some f when f <> "" && String.starts_with ~prefix:"https://" endpoint ->
      Some f
  | _ -> None

(* The fix for a session that could not be checked. Without the trust that
   keystile run started with, an HTTPS Web API with another certificate fails
   to verify (ocaml-tls says "authentication failure"); pointing elsewhere
   would not help. *)
let session_fix ~endpoint (e : Output.error) =
  let contains s sub =
    let n = String.length sub in
    let rec go i =
      i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
    in
    go 0
  in
  let authentication =
    e.code = "unreachable" && contains e.message ": authentication failure"
  in
  if e.code = "unauthorized" then
    "the session expired or was revoked: start the agent again with keystile \
     run"
  else if endpoint_ca_file ~endpoint <> None && authentication then
    "the Web API's certificate is not trusted by the trust that keystile run \
     started with (KEYSTILE_ENDPOINT_CA_FILE): ask a person to check it"
  else if String.starts_with ~prefix:"https://" endpoint && authentication then
    "under keystile run, SSL_CERT_FILE trusts only keystile's CA, so the HTTPS \
     Web API cannot be checked from here: ask a person to check the session on \
     the Web UI, or to run keystile doctor outside keystile run"
  else "set KEYSTILE_ENDPOINT to the Web API, or pass --endpoint"

let agent_checks ~endpoint =
  let run_fix = "run the agent with keystile run -- <command>" in
  match proxy_url () with
  | None ->
      Lwt.return
        [
          check ~fix:run_fix "environment" Fail
            "HTTPS_PROXY is not set, so traffic does not go through keystile";
        ]
  | Some proxy -> (
      match session_token proxy with
      | None ->
          Lwt.return
            [
              check ~fix:run_fix "environment" Fail
                "HTTPS_PROXY holds no session token (ks_sess_...)";
            ]
      | Some token ->
          let ca_file = Sys.getenv_opt "SSL_CERT_FILE" in
          let expected =
            List.map fst
              (Keystile_core.Proxy_env.vars ~proxy_url:proxy
                 ~ca_file:(Option.value ca_file ~default:"")
                 ())
          in
          let missing =
            List.filter
              (fun n ->
                match Sys.getenv_opt n with Some v -> v = "" | None -> true)
              expected
          in
          let env_check =
            if missing = [] then
              check "environment" Pass
                "the proxy variables are set, with a session token"
            else
              check ~fix:run_fix "environment" Warn
                ("not set: " ^ String.concat ", " missing
               ^ "; some tools may not use the proxy or trust its CA")
          in
          let proxy_uri = Uri.of_string proxy in
          let host = Uri.host_with_default ~default:"127.0.0.1" proxy_uri
          and port = Option.value (Uri.port proxy_uri) ~default:80 in
          let* reach =
            with_timeout (fun () ->
                let* a = resolve host port in
                match a with
                | Error e -> Lwt.return (Error e)
                | Ok a ->
                    let* fd = tcp_connect a in
                    let+ () = close fd in
                    Ok ())
          in
          let proxy_check =
            match reach with
            | Ok () ->
                check "proxy" Pass (Printf.sprintf "%s:%d answers" host port)
            | Error e ->
                check
                  ~fix:
                    "check that keystile server runs and that this machine \
                     reaches its proxy address"
                  "proxy" Fail
                  (Printf.sprintf "cannot reach the proxy at %s:%d: %s" host
                     port e)
          in
          let call =
            match endpoint_ca_file ~endpoint with
            | Some ca_file -> Api_client.call_trusting ~ca_file ~endpoint ~token
            | None -> Api_client.call ~endpoint ~token
          in
          let* session = timed_call call `GET "/api/v1/session" in
          (* Where the agent can propose a service: one line, from the
             session's answer. *)
          let proposals_check =
            match session with
            | Error _ -> check "proposals" Skip "the session was not checked"
            | Ok body -> (
                match Yojson.Safe.from_string body with
                | exception _ ->
                    check "proposals" Skip "the session was not checked"
                | j -> (
                    match Yojson.Safe.Util.member "proposals_url" j with
                    (* proposals_url comes from --public-url, which the agent
                       may not reach; it proposes at KEYSTILE_ENDPOINT. *)
                    | `String _ ->
                        check "proposals" Pass
                          ("the vault takes proposals at "
                          ^ Api_client.without_userinfo endpoint
                          ^ "/api/v1/session/proposals")
                    | _ ->
                        check "proposals" Skip
                          "the vault does not take proposals"))
          in
          let session_check, services =
            match session with
            | Error (e : Output.error) ->
                ( check ~fix:(session_fix ~endpoint e) "session" Fail e.message,
                  [] )
            | Ok body -> (
                match Yojson.Safe.from_string body with
                | exception _ ->
                    (check "session" Fail "the Web API did not answer JSON", [])
                | j ->
                    let open Yojson.Safe.Util in
                    let s k =
                      match member k j with `String v -> v | _ -> "?"
                    in
                    let services =
                      match member "services" j with `List l -> l | _ -> []
                    in
                    (* The hosts that the session reaches, so that an agent
                       knows what to ask for without the token. *)
                    let hosts =
                      List.map
                        (fun sv ->
                          let port =
                            match member "port" sv with `Int p -> p | _ -> 443
                          in
                          Printf.sprintf "%s:%d"
                            (match member "host" sv with
                            | `String h -> h
                            | _ -> "?")
                            port)
                        services
                    in
                    let message =
                      Printf.sprintf
                        "agent %s on vault %s (%s), %d service%s%s, until %s"
                        (s "agent") (s "vault")
                        (s "unmatched_host_policy")
                        (List.length services)
                        (if List.length services = 1 then "" else "s")
                        (if hosts = [] then ""
                         else " (" ^ String.concat ", " hosts ^ ")")
                        (s "expires_at")
                    in
                    if s "unmatched_host_policy" = "deny" && services = [] then
                      ( check
                          ~fix:
                            "ask the person to add a service for the host to \
                             the vault"
                          "session" Warn
                          (message ^ ": every host is refused"),
                        services )
                    else (check "session" Pass message, services))
          in
          let* ca_pem = timed_call call `GET "/api/v1/ca.pem" in
          let ca_check, authenticator =
            match ca_file with
            | None ->
                ( check ~fix:run_fix "ca" Fail
                    "SSL_CERT_FILE is not set, so tools do not trust \
                     keystile's CA",
                  None )
            | Some path -> (
                match In_channel.with_open_bin path In_channel.input_all with
                | exception Sys_error e ->
                    ( check ~fix:run_fix "ca" Fail
                        ("cannot read SSL_CERT_FILE: " ^ e),
                      None )
                | file -> (
                    let authenticator =
                      match X509.Certificate.decode_pem_multiple file with
                      | Ok certs ->
                          Some
                            (X509.Authenticator.chain_of_trust
                               ~time:(fun () -> Some (Ptime_clock.now ()))
                               certs)
                      | Error _ -> None
                    in
                    match ca_pem with
                    | Ok pem when String.trim pem = String.trim file ->
                        ( check "ca" Pass "SSL_CERT_FILE is keystile's CA",
                          authenticator )
                    | Ok _ ->
                        ( check ~fix:run_fix "ca" Fail
                            "SSL_CERT_FILE is not the CA of this keystile",
                          authenticator )
                    | Error e ->
                        ( check "ca" Skip
                            ("cannot get the CA from the Web API: " ^ e.message),
                          authenticator )))
          in
          let* tls_check =
            let plain s =
              match Yojson.Safe.Util.member "host" s with
              | `String h when not (String.contains h '*') ->
                  let port =
                    match Yojson.Safe.Util.member "port" s with
                    | `Int p -> p
                    | _ -> 443
                  in
                  Some (h, port)
              | _ -> None
            in
            match (authenticator, List.find_map plain services) with
            | None, _ ->
                Lwt.return
                  (check "tls" Skip
                     "no CA to check the proxy's certificates with")
            | _, None ->
                Lwt.return
                  (check "tls" Skip "no service with a plain host to try")
            | Some authenticator, Some (h, p) -> (
                let+ r =
                  with_timeout (fun () ->
                      tls_through_proxy ~proxy:proxy_uri ~token ~authenticator h
                        p)
                in
                match r with
                | Ok () ->
                    check "tls" Pass
                      (Printf.sprintf
                         "the proxy's certificate for %s is trusted (no \
                          request was sent)"
                         h)
                | Error e ->
                    check ~fix:run_fix "tls" Fail
                      (Printf.sprintf "TLS to %s through the proxy: %s" h e))
          in
          Lwt.return
            [
              env_check;
              proxy_check;
              session_check;
              proposals_check;
              ca_check;
              tls_check;
            ])

(* The server's side *)

let sockaddr_string = function
  | Unix.ADDR_INET (a, p) ->
      let a = Unix.string_of_inet_addr a in
      if String.contains a ':' then Printf.sprintf "[%s]:%d" a p
      else Printf.sprintf "%s:%d" a p
  | Unix.ADDR_UNIX p -> p

let is_loopback = function
  | Unix.ADDR_INET (a, _) ->
      let s = Unix.string_of_inet_addr a in
      String.starts_with ~prefix:"127." s || s = "::1"
  | Unix.ADDR_UNIX _ -> true

let private_mode path =
  match Unix.stat path with
  | { st_perm; _ } -> Some (st_perm land 0o077 = 0, st_perm)
  | exception Unix.Unix_error _ -> None

(* Whether the address can be listened on now; if not, whether a keystile
   answers /healthz there. *)
let listen_check ~id ~what ~healthz addr =
  let fd =
    Unix.socket ~cloexec:true (Unix.domain_of_sockaddr addr) Unix.SOCK_STREAM 0
  in
  let bound =
    match
      Unix.setsockopt fd Unix.SO_REUSEADDR true;
      Unix.bind fd addr
    with
    | () -> Ok ()
    | exception Unix.Unix_error (e, _, _) -> Error e
  in
  Unix.close fd;
  match bound with
  | Ok () ->
      Lwt.return
        (check id Pass
           (Printf.sprintf "%s can listen on %s" what (sockaddr_string addr)))
  | Error Unix.EADDRINUSE -> (
      let+ up = healthz () in
      match up with
      | true ->
          check id Pass
            (Printf.sprintf "a keystile server is running on %s"
               (sockaddr_string addr))
      | false ->
          check
            ~fix:
              (Printf.sprintf
                 "stop what uses it, or give another address with --%s" id)
            id Fail
            (Printf.sprintf "%s is in use by something else"
               (sockaddr_string addr)))
  | Error e ->
      Lwt.return
        (check
           ~fix:(Printf.sprintf "give another address with --%s" id)
           id Fail
           (Printf.sprintf "cannot listen on %s: %s" (sockaddr_string addr)
              (Unix.error_message e)))

let healthz addr () =
  let endpoint = "http://" ^ sockaddr_string addr in
  let+ r = timed_call (Api_client.call ~endpoint ~token:"") `GET "/healthz" in
  Result.is_ok r

(* A path as the shell reads it, quoted only when it needs to be. *)
let shell_word s =
  let plain = function
    | 'a' .. 'z'
    | 'A' .. 'Z'
    | '0' .. '9'
    | '/' | '.' | '_' | '-' | '+' | ':' | '@' | '%' | ',' | '=' ->
        true
    | _ -> false
  in
  if s <> "" && String.for_all plain s then s else Filename.quote s

let days_between a b = Ptime.Span.to_float_s (Ptime.diff b a) /. 86400.

let is_local_host h =
  h = "" || h = "localhost"
  || (String.length h > 0 && h.[0] = '/')
  ||
  match Ipaddr.of_string h with
  | Ok (Ipaddr.V4 a) -> Ipaddr.V4.Prefix.(mem a loopback)
  | Ok (Ipaddr.V6 a) -> Ipaddr.V6.compare a Ipaddr.V6.localhost = 0
  | Error _ -> false

(* A connection to another machine that libpq would make without TLS, or
   without checking the server's certificate (require) or its host name
   (verify-ca): anything but verify-full. The address that libpq connects to
   is hostaddr when it is given. *)
let sslmode_check url =
  let host =
    match
      (Uri.get_query_param url "hostaddr", Uri.get_query_param url "host")
    with
    | Some a, _ -> a
    | None, Some h -> h
    | None, None -> Option.value (Uri.host url) ~default:""
  in
  let warn message =
    [
      check ~fix:"add sslmode=verify-full to the database URL" "database_tls"
        Warn message;
    ]
  in
  match Uri.get_query_param url "sslmode" with
  | Some "verify-full" -> []
  | _ when is_local_host host -> []
  | Some "require" ->
      warn
        (Printf.sprintf
           "sslmode is require: the connection to %s does not check the \
            server's certificate"
           host)
  | Some "verify-ca" ->
      warn
        (Printf.sprintf
           "sslmode is verify-ca: the connection to %s does not check the \
            server's host name"
           host)
  | mode ->
      warn
        (Printf.sprintf "sslmode is %s: the connection to %s may not use TLS"
           (Option.value mode ~default:"not set (prefer)")
           host)

(* Rows written by a version that accepted what this one refuses, such as a
   path prefix with a stray %: they still load; a request that such a prefix
   would match is refused with 400. A prefix that is only not normalized
   matches as before. *)
let stored_check = function
  | None ->
      check "stored_rows" Skip
        "checked once keystile server has migrated the database"
  | Some (Error e) ->
      check "stored_rows" Fail
        ("cannot read the services: " ^ Store.error_message e)
  | Some (Ok []) ->
      check "stored_rows" Pass
        "every stored service and pending proposal is valid"
  | Some (Ok (problems : Store.stored_problem list)) ->
      check
        ~fix:
          ("change the path prefix of each service, or delete the service, in \
            the Web UI, the Web API or Terraform; reject each pending proposal \
            in the Web UI: " ^ page_paths)
        "stored_rows" Warn
        (String.concat "; "
           (List.map
              (fun (p : Store.stored_problem) ->
                Printf.sprintf "vault %s, %s: %s" p.vault p.what p.problem)
              problems))

let server_checks (config : Server.config) ~master_password =
  let database = config.database in
  let init_fix =
    match database with
    | Data_dir dir ->
        Printf.sprintf "keystile init --data-dir %s" (shell_word dir)
    | Url _ -> "keystile init, with the same database URL"
  in
  (* The data directory: checked before the database in it. A PostgreSQL
     database has none. *)
  let dir_checks =
    match database with
    | Url url -> Ok (sslmode_check url)
    | Data_dir dir ->
        if not (Sys.file_exists dir && Sys.is_directory dir) then
          Error
            [ check ~fix:init_fix "data_dir" Fail (dir ^ " does not exist") ]
        else
          Ok
            [
              (match private_mode dir with
              | Some (true, _) ->
                  check "data_dir" Pass (dir ^ " is private to its owner")
              | Some (false, perm) ->
                  check
                    ~fix:(Printf.sprintf "chmod 700 %s" (shell_word dir))
                    "data_dir" Warn
                    (Printf.sprintf "%s has mode %o: others can read it" dir
                       perm)
              | None -> check "data_dir" Fail ("cannot read " ^ dir));
            ]
  in
  let where =
    match database with
    | Data_dir _ -> ""
    | Url _ -> Printf.sprintf "PostgreSQL at %s: " (Server.describe database)
  in
  let* store_checks =
    match dir_checks with
    | Error checks -> Lwt.return checks
    | Ok dir_checks -> (
        let* r =
          Server.with_store_read_only database (fun store ->
              let ( let*? ) p f =
                Lwt.bind p (function
                  | Ok x -> f x
                  | Error e -> Lwt.return (Error (Store.error_message e)))
              in
              let*? version = Store.schema_version store in
              let*? key = Store.get_master_key store in
              let*? ca = Store.get_ca store in
              let* unlocked =
                match (master_password, key) with
                | Some mp, Some _ ->
                    let+ r = Server.unlock store ~master_password:mp in
                    Some (Result.is_ok r)
                | _ -> Lwt.return None
              in
              (* An older schema is migrated first; its rows are read then. *)
              let* problems =
                if version = Store.latest_schema_version then
                  Lwt.map Option.some
                    (Store.stored_problems store ~now:(Ptime_clock.now ()))
                else Lwt.return None
              in
              Lwt.return (Ok (version, key <> None, ca, unlocked, problems)))
        in
        match r with
        | Error e ->
            (* Only a missing database calls for init: one that is there but
             cannot be read must not be replaced. *)
            let fix =
              match database with
              | Url _ ->
                  "check the database URL, that the server is up, and the \
                   user's rights; keystile init creates the tables"
              | Data_dir dir ->
                  if Sys.file_exists (Server.db_path dir) then
                    Printf.sprintf
                      "check that the user running doctor owns %s and can \
                       write it, or restore it: %s"
                      (shell_word dir) page_backups
                  else init_fix
            in
            Lwt.return (dir_checks @ [ check ~fix "database" Fail (where ^ e) ])
        | Ok (version, has_key, ca, unlocked, problems) ->
            let latest = Store.latest_schema_version in
            let db_check =
              if version > latest then
                check ~fix:"run the keystile that wrote it, or a newer one"
                  "database" Fail
                  (Printf.sprintf
                     "schema version %d is newer than this keystile knows (%d)"
                     version latest)
              else if version < latest then
                check ~fix:page_backups "database" Warn
                  (Printf.sprintf
                     "schema version %d; keystile server migrates it to %d \
                      when it starts: back it up first"
                     version latest)
              else if not has_key then
                check ~fix:init_fix "database" Fail
                  "the database has no data key"
              else
                check "database" Pass
                  (Printf.sprintf "%sschema version %d" where version)
            in
            let password_check =
              match unlocked with
              | None when not has_key ->
                  check "master_password" Skip "no data key"
              | None ->
                  check "master_password" Skip
                    "not given; give it with --master-password-file, \
                     --password-stdin or KEYSTILE_MASTER_PASSWORD to check it"
              | Some true ->
                  check "master_password" Pass "it opens the data key"
              | Some false ->
                  check ~fix:page_master_password "master_password" Fail
                    "it does not open the data key: keystile server would stop"
            in
            let ca_check =
              match ca with
              | None -> check ~fix:init_fix "ca" Fail "the database has no CA"
              | Some { cert_pem; _ } -> (
                  match X509.Certificate.decode_pem cert_pem with
                  | Error (`Msg m) ->
                      check "ca" Fail ("the CA does not decode: " ^ m)
                  | Ok cert ->
                      let _, until = X509.Certificate.validity cert in
                      let left = days_between (Ptime_clock.now ()) until in
                      if left < 0. then check "ca" Fail "the CA has expired"
                      else if left < 30. then
                        check "ca" Warn
                          (Printf.sprintf "the CA expires in %.0f days" left)
                      else
                        check "ca" Pass
                          (Printf.sprintf "the CA is valid for %.0f more days"
                             left))
            in
            Lwt.return
              (dir_checks
              @ [ db_check; password_check; ca_check; stored_check problems ]))
  in
  let* api_check =
    match config.api with
    | None -> Lwt.return (check "listen" Skip "the Web API is off")
    | Some addr ->
        listen_check ~id:"listen" ~what:"the Web API" ~healthz:(healthz addr)
          addr
  in
  let* proxy_checks =
    match config.proxy with
    | None -> Lwt.return [ check "proxy-listen" Skip "the proxy is off" ]
    | Some addr ->
        let healthz () =
          match config.api with
          | Some a -> healthz a ()
          | None -> Lwt.return false
        in
        let+ c =
          listen_check ~id:"proxy-listen" ~what:"the proxy" ~healthz addr
        in
        if is_loopback addr then [ c ]
        else
          [
            c;
            check ~fix:page_network "proxy-exposed" Warn
              (Printf.sprintf
                 "the proxy listens on %s over plain HTTP: keep it on a \
                  trusted network"
                 (sockaddr_string addr));
          ]
  in
  let* oidc_checks =
    match Server.oidc_client config with
    | Error e -> Lwt.return [ check ~fix:page_oidc "oidc" Fail e ]
    | Ok None -> Lwt.return [ check "oidc" Skip "no --oidc-issuer" ]
    | Ok (Some (o : Keystile_web.Api.oidc)) -> (
        let public_url =
          match config.oidc with Some o -> o.public_url | None -> ""
        in
        let url_check =
          if Keystile_oidc.Oidc.secure_uri (Uri.of_string public_url) then []
          else
            [
              check ~fix:"serve the Web UI over HTTPS, behind a reverse proxy"
                "public_url" Warn
                (public_url ^ " is not HTTPS: the provider sends codes to it");
            ]
        in
        let+ r =
          with_timeout (fun () ->
              let+ r =
                Keystile_oidc.Oidc.discover o.client ~now:(Ptime_clock.now ())
              in
              Ok r)
        in
        url_check
        @
        match r with
        | Ok (Ok ()) ->
            [
              check "oidc" Pass
                "the provider's discovery document matches the issuer";
            ]
        | Ok (Error (`Unavailable m)) | Error m ->
            [
              check
                ~fix:
                  "check --oidc-issuer, the network, and --oidc-ca-file for a \
                   private CA"
                "oidc" Fail m;
            ])
  in
  Lwt.return (store_checks @ (api_check :: proxy_checks) @ oidc_checks)
