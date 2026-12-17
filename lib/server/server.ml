open Lwt.Syntax
module Crypto = Keystile_crypto.Crypto
module Store = Keystile_store.Store
module Ca = Keystile_ca.Ca
module Proxy = Keystile_proxy.Proxy
module Master_key = Keystile_web.Master_key
module Api = Keystile_web.Api

let src = Logs.Src.create "keystile.server" ~doc:"keystile server"

module Log = (val Logs.src_log src : Logs.LOG)

let non_empty = function Some "" | None -> None | Some s -> Some s

let default_data_dir ?(getenv = Sys.getenv_opt) () =
  match non_empty (getenv "KEYSTILE_DATA_DIR") with
  | Some d -> d
  | None -> (
      match non_empty (getenv "XDG_DATA_HOME") with
      | Some d -> Filename.concat d "keystile"
      | None ->
          let home = Option.value (non_empty (getenv "HOME")) ~default:"." in
          List.fold_left Filename.concat home [ ".local"; "share"; "keystile" ])

let db_path dir = Filename.concat dir "keystile.db"
let min_password_length = Master_key.min_password_length

let ( let*? ) p f =
  Lwt.bind p (function Ok x -> f x | Error e -> Lwt.return (Error e))

let store_r p = Lwt.map (Result.map_error Store.error_message) p
let check_password = Master_key.check_password

let check_email e =
  let bad c = c = ' ' || Char.code c < 32 || Char.code c = 127 in
  match String.index_opt e '@' with
  | Some i when i > 0 && i < String.length e - 1 && not (String.exists bad e) ->
      Ok ()
  | _ -> Error (Printf.sprintf "%S is not an email address" e)

let rec mkdir_p dir perm =
  if not (Sys.file_exists dir) then (
    mkdir_p (Filename.dirname dir) 0o755;
    Unix.mkdir dir perm)

type database = Data_dir of string | Url of Uri.t

let describe = function Data_dir d -> d | Url u -> Store.redacted_url u

let open_store path =
  let*? store = store_r (Store.open_file path) in
  Lwt.return (Ok store)

let use store f = Lwt.finalize (fun () -> f store) (fun () -> Store.close store)

let no_database data_dir =
  Lwt.return
    (Error
       (Printf.sprintf "there is no database in %s; run keystile init" data_dir))

let with_store database f =
  match database with
  | Url u ->
      let*? store = store_r (Store.open_url u) in
      use store f
  | Data_dir data_dir ->
      let path = db_path data_dir in
      if not (Sys.file_exists path) then no_database data_dir
      else
        let*? store = open_store path in
        use store f

let with_store_read_only database f =
  match database with
  | Url u ->
      let*? store = store_r (Store.open_url_read_only u) in
      use store f
  | Data_dir data_dir ->
      let path = db_path data_dir in
      if not (Sys.file_exists path) then no_database data_dir
      else
        let*? store = store_r (Store.open_read_only path) in
        use store f

let migrate_db ~data_dir ~url ~dry_run =
  let path = db_path data_dir in
  if not (Sys.file_exists path) then no_database data_dir
  else
    let*? from = store_r (Store.open_read_only path) in
    use from (fun from ->
        (* The source's schema is checked before the target is touched. *)
        let*? counts = store_r (Store.row_counts from) in
        if dry_run then Lwt.return (Ok counts)
        else
          (* The target is looked at before open_url migrates it. *)
          let*? () = store_r (Store.check_copy_target url) in
          let*? into = store_r (Store.open_url url) in
          use into (fun into -> store_r (Store.copy_into ~from ~into)))

let init ?(scrypt = Crypto.default_scrypt) ~database ~master_password ~email
    ~owner_password () =
  let checks =
    let ( let* ) = Result.bind in
    let* () = check_password "master password" master_password in
    let* () = check_password "owner password" owner_password in
    check_email email
  in
  match checks with
  | Error e -> Lwt.return (Error e)
  | Ok () -> (
      (* PostgreSQL needs no data directory. *)
      let opened =
        match database with
        | Url u -> Ok (fun () -> store_r (Store.open_url u))
        | Data_dir data_dir -> (
            match mkdir_p data_dir 0o700 with
            | exception Unix.Unix_error (e, _, p) ->
                Error
                  (Printf.sprintf "cannot create %s: %s" p
                     (Unix.error_message e))
            | () -> Ok (fun () -> open_store (db_path data_dir)))
      in
      match opened with
      | Error e -> Lwt.return (Error e)
      | Ok open_ ->
          let*? store = open_ () in
          use store (fun store ->
              let already =
                Error
                  (Printf.sprintf "keystile is already initialized in %s"
                     (describe database))
              in
              let*? existing = store_r (Store.get_master_key store) in
              if existing <> None then Lwt.return already
              else
                let dek, raw = Crypto.generate_key () in
                let w =
                  Crypto.wrap_dek ~params:scrypt ~password:master_password raw
                in
                (* Another init may have written its key since: only the one
                   that wrote it goes on to make the CA and the owner. *)
                let*? created = Master_key.create store w in
                if not created then Lwt.return already
                else
                  let*? _ = Ca.load_or_create store dek in
                  let*? _ =
                    store_r
                      (Store.create_user store ~email
                         ~password_hash:
                           (Crypto.hash_password ~params:scrypt owner_password)
                         ~instance_role:Keystile_core.Role.Owner)
                  in
                  Lwt.return (Ok ())))

let unlock store ~master_password = Master_key.unlock store ~master_password

let ca_pem store =
  let*? ca = store_r (Store.get_ca store) in
  Lwt.return
    (match ca with
    | Some { cert_pem; _ } -> Ok cert_pem
    | None -> Error "there is no CA; run keystile init")

type retention = { days : int; max_rows_per_vault : int; audit_days : int }

let default_retention =
  { days = 7; max_rows_per_vault = 10_000; audit_days = 365 }

let retention store =
  let int_setting key default =
    let+ r = Store.get_setting store key in
    match r with
    | Ok (Some v) -> (
        match int_of_string_opt v with Some n when n >= 0 -> n | _ -> default)
    | Ok None -> default
    | Error e ->
        Log.warn (fun m -> m "setting %s: %s" key (Store.error_message e));
        default
  in
  let* days = int_setting "log_retention_days" default_retention.days in
  let* max_rows_per_vault =
    int_setting "log_max_rows_per_vault" default_retention.max_rows_per_vault
  in
  let+ audit_days =
    int_setting "audit_retention_days" default_retention.audit_days
  in
  (* The Web API keeps it in 30 to 3650; a value written otherwise is held
     there too, so that the record is never trimmed to nothing. *)
  { days; max_rows_per_vault; audit_days = max 30 (min 3650 audit_days) }

let trim_logs store ~now =
  let* r = retention store in
  (* The epoch, so that nothing is trimmed, for more days than a time can go
     back, or than an int holds as seconds: those would wrap around, even to a
     time in the future, which trims everything. *)
  let days_ago d =
    if d > max_int / 86_400 then Ptime.epoch
    else
      Option.value ~default:Ptime.epoch
        (Ptime.sub_span now (Ptime.Span.of_int_s (d * 86_400)))
  in
  let*? () =
    store_r
      (Store.trim_logs store ~older_than:(days_ago r.days)
         ~max_rows_per_vault:r.max_rows_per_vault)
  in
  let*? () =
    store_r (Store.trim_audit store ~older_than:(days_ago r.audit_days))
  in
  (* Proposals past their time read as expired already; this records it. *)
  store_r (Store.expire_proposals store ~now)

type oidc = {
  public_url : string;
  issuer : string;
  client_id : string;
  client_secret : string option;
  name : string;
  ca_file : string option;
  create_users : bool;
  create_users_claim : string option;
}

type web_socket = { path : string; group : string option }

type config = {
  database : database;
  api : Unix.sockaddr option;
  web_socket : web_socket option;
  proxy : Unix.sockaddr option;
  proxy_public : (string * int) option;
  allow_private : Ipaddr.Prefix.t list;
  upstream_authenticator : X509.Authenticator.t option;
  resolve : (string -> Ipaddr.t list Lwt.t) option;
  secure_cookies : bool;
  trusted_proxies : Ipaddr.Prefix.t list;
  proxy_limits : Proxy.limits;
  web_limits : Web_listener.limits;
  oidc : oidc option;
  password_login : bool;
  max_sessions_per_agent : int;
  public_url : string option;
}

type listening = Proxy of Unix.sockaddr | Api of Unix.sockaddr

let trim_every = 15. *. 60.

let rec trim_loop store =
  let* r = trim_logs store ~now:(Ptime_clock.now ()) in
  (match r with
  | Ok () -> ()
  | Error e -> Log.warn (fun m -> m "trimming the logs: %s" e));
  let* () = Lwt_unix.sleep trim_every in
  trim_loop store

let string_of_sockaddr = function
  | Unix.ADDR_UNIX p -> p
  | Unix.ADDR_INET (a, port) ->
      Printf.sprintf "%s:%d" (Unix.string_of_inet_addr a) port

(* Where agents reach the proxy: loopback when it listens on every address. *)
let reachable = function
  | Unix.ADDR_INET (a, port) ->
      let host =
        if a = Unix.inet_addr_any then "127.0.0.1"
        else if a = Unix.inet6_addr_any then "::1"
        else Unix.string_of_inet_addr a
      in
      Some (host, port)
  | Unix.ADDR_UNIX _ -> None

(* A DNS name, or an IP address other than 0.0.0.0 and ::, with a port. An
   IPv6 address is in brackets, as in a URL: fd00::1:80 could be either. *)
let parse_proxy_address s =
  let bad =
    Error "expected HOST:PORT, such as keystile:14322 or [fd00::1]:14322"
  in
  match String.rindex_opt s ':' with
  | None -> bad
  | Some i -> (
      let host = String.sub s 0 i
      and port = String.sub s (i + 1) (String.length s - i - 1) in
      let n = String.length host in
      let bracketed = n >= 2 && host.[0] = '[' && host.[n - 1] = ']' in
      let host = if bracketed then String.sub host 1 (n - 2) else host in
      let brackets = String.contains host '[' || String.contains host ']' in
      let label l =
        let n = String.length l in
        n > 0 && n <= 63
        && l.[0] <> '-'
        && l.[n - 1] <> '-'
        && String.for_all
             (function
               | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' -> true
               | _ -> false)
             l
      in
      let host_ok =
        match Ipaddr.of_string host with
        | Ok (Ipaddr.V6 a) ->
            bracketed && not (Ipaddr.V6.compare a Ipaddr.V6.unspecified = 0)
        | Ok (Ipaddr.V4 a) ->
            (not bracketed) && not (Ipaddr.V4.compare a Ipaddr.V4.any = 0)
        | Error _ ->
            (* A last label of digits only is a bad IP address, not a name:
               10.0.0.256, 1.2.3, 0. *)
            let labels = String.split_on_char '.' host in
            let last = List.nth labels (List.length labels - 1) in
            (not bracketed)
            && (not (String.contains host ':'))
            && String.length host <= 253
            && List.for_all label labels
            && not
                 (String.for_all
                    (function '0' .. '9' -> true | _ -> false)
                    last)
      in
      match int_of_string_opt port with
      | Some p
        when (not brackets) && host_ok && p >= 1 && p <= 65535
             && String.for_all (function '0' .. '9' -> true | _ -> false) port
        ->
          Ok (host, p)
      | _ -> bad)

let cannot_listen addr e =
  Printf.sprintf "cannot listen on %s: %s" (string_of_sockaddr addr)
    (Unix.error_message e)

(* Runs the long-lived tasks until [stop] resolves or one of them stops: none
   of them should, so whichever stops ends the server with an error. *)
let run_until_one_stops ~stop tasks =
  let stopped (name, p) =
    Lwt.catch
      (fun () ->
        let+ () = p in
        Error (Printf.sprintf "the %s stopped" name))
      (function
        | Lwt.Canceled -> Lwt.fail Lwt.Canceled
        | Unix.Unix_error (e, f, _) ->
            Lwt.return
              (Error
                 (Printf.sprintf "the %s failed: %s: %s" name f
                    (Unix.error_message e)))
        | e ->
            Lwt.return
              (Error
                 (Printf.sprintf "the %s failed: %s" name (Printexc.to_string e))))
  in
  Lwt.pick (stop :: List.map stopped tasks)

(* SIGTERM and SIGINT end the server without an error. keystile handles them
   itself: as PID 1 in a container, a signal without a handler does nothing.
   The handlers are in place before anything listens. *)
let with_stop_signals f =
  let signalled, wake = Lwt.wait () in
  let handlers =
    List.map
      (fun s ->
        Lwt_unix.on_signal s (fun s ->
            if Lwt.is_sleeping signalled then Lwt.wakeup_later wake s))
      [ Sys.sigterm; Sys.sigint ]
  in
  let stop =
    let+ s = signalled in
    Log.info (fun m -> m "stopping on %s" (Sys.signal_to_string s));
    Ok ()
  in
  Lwt.finalize
    (fun () -> f stop)
    (fun () ->
      List.iter Lwt_unix.disable_signal_handler handlers;
      Lwt.return_unit)

let listen addr =
  Lwt.catch
    (fun () ->
      let+ fd = Proxy.listen addr in
      Ok fd)
    (function
      | Unix.Unix_error (e, _, _) -> Lwt.return (Error (cannot_listen addr e))
      | e -> Lwt.fail e)

let close_all fds =
  Lwt_list.iter_s
    (fun fd ->
      Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit))
    fds

module Oidc = Keystile_oidc.Oidc

let callback_url public_url path =
  let u = Uri.of_string public_url in
  match (Uri.scheme u, Uri.host u, Uri.query u, Uri.fragment u) with
  | Some ("https" | "http"), Some h, [], None when h <> "" ->
      let base =
        if String.ends_with ~suffix:"/" public_url then
          String.sub public_url 0 (String.length public_url - 1)
        else public_url
      in
      Ok (base ^ path)
  | _ ->
      Error
        (Printf.sprintf "--public-url %S is not an http or https URL" public_url)

let redirect_uri public_url = callback_url public_url "/oidc/callback"

(* Where agents and people reach the Web API: --public-url, else the address
   it listens on (loopback for every address); none on a socket alone. *)
let api_url config api_fd =
  match config.public_url with
  | Some u -> Result.to_option (callback_url u "")
  | None -> (
      match Option.map Lwt_unix.getsockname api_fd with
      | Some addr -> (
          match reachable addr with
          | Some (host, port) ->
              let host =
                if String.contains host ':' then "[" ^ host ^ "]" else host
              in
              Some (Printf.sprintf "http://%s:%d" host port)
          | None -> None)
      | None -> None)

let connect_callback config =
  match config.public_url with
  | None -> Ok None
  | Some u ->
      Result.map
        (fun s -> Some (Uri.of_string s))
        (callback_url u "/oauth/callback")

let oidc_client ?http config =
  let ( let* ) = Result.bind in
  match config.oidc with
  | None ->
      if config.password_login then Ok None
      else Error "--no-password-login needs --oidc-issuer"
  | Some o ->
      let* () =
        if Oidc.secure_uri (Uri.of_string o.issuer) then Ok ()
        else Error (Printf.sprintf "--oidc-issuer %S is not HTTPS" o.issuer)
      in
      let* () =
        if o.client_id = "" then Error "--oidc-client-id is required" else Ok ()
      in
      let* create_users =
        match (o.create_users, o.create_users_claim) with
        | false, None -> Ok None
        | true, None ->
            (* Anyone the provider lets log in would get a user. *)
            Error
              "--oidc-create-users needs --oidc-create-users-claim, such as \
               groups=keystile-users"
        | false, Some _ ->
            Error "--oidc-create-users-claim needs --oidc-create-users"
        | true, Some c ->
            Result.map Option.some
              (Result.map_error
                 (fun e -> "--oidc-create-users-claim: " ^ e)
                 (Oidc.required_claim_of_string c))
      in
      let* redirect_uri = redirect_uri o.public_url in
      let* http =
        match http with
        | Some h -> Ok h
        | None ->
            let* authenticator =
              match o.ca_file with
              | Some f -> Keystile_oidc.Oidc_http.ca_authenticator f
              | None -> Proxy.system_authenticator ()
            in
            Ok (Keystile_oidc.Oidc_http.http ~authenticator ())
      in
      let client =
        Oidc.create
          {
            issuer = o.issuer;
            client_id = o.client_id;
            client_secret = o.client_secret;
            redirect_uri;
          }
          http
      in
      Ok (Some { Api.client; name = o.name; create_users })

let serve config ~master_password ~on_ready =
  with_stop_signals @@ fun stop ->
  match (oidc_client config, connect_callback config) with
  | Error e, _ | _, Error e -> Lwt.return (Error e)
  | Ok oidc, Ok connect_callback ->
      with_store config.database (fun store ->
          let*? dek = unlock store ~master_password in
          (* Logins wait in the database, so that any server finishes them. *)
          let oidc =
            Option.map
              (fun (o : Api.oidc) ->
                {
                  o with
                  client = Oidc.with_flows o.client (Api.oidc_flows store dek);
                })
              oidc
          in
          let*? ca = Ca.load_or_create store dek in
          let*? upstream_authenticator =
            Lwt.return
              (match config.upstream_authenticator with
              | Some a -> Ok a
              | None -> Proxy.system_authenticator ())
          in
          let*? proxy_fd =
            match config.proxy with
            | None -> Lwt.return (Ok None)
            | Some addr ->
                let*? fd = listen addr in
                Lwt.return (Ok (Some fd))
          in
          let* api_fd =
            match config.api with
            | None | Some (Unix.ADDR_UNIX _) -> Lwt.return (Ok None)
            | Some (Unix.ADDR_INET _ as addr) ->
                let*? fd = listen addr in
                Lwt.return (Ok (Some fd))
          in
          (* The socket serves the same handler, so only next to the API. *)
          let* socket_fd =
            match (api_fd, config.web_socket) with
            | Ok (Some _), Some w ->
                let+ r = Web_listener.listen_unix ~path:w.path ~group:w.group in
                Result.map Option.some r
            | _ -> Lwt.return (Ok None)
          in
          let fds =
            List.filter_map Fun.id
              [
                proxy_fd;
                Result.value api_fd ~default:None;
                Result.value socket_fd ~default:None;
              ]
          in
          Lwt.finalize
            (fun () ->
              match (api_fd, socket_fd) with
              | Error e, _ | _, Error e -> Lwt.return (Error e)
              | Ok api_fd, Ok socket_fd ->
                  let api_url = api_url config api_fd in
                  let proxy_task, proxy_addr =
                    match proxy_fd with
                    | None -> ([], None)
                    | Some fd ->
                        let cfg : Proxy.config =
                          {
                            store;
                            dek;
                            ca;
                            upstream_authenticator;
                            allow_private = config.allow_private;
                            resolve =
                              Option.value config.resolve
                                ~default:Proxy.system_resolve;
                            oauth =
                              Proxy.oauth_http
                                ~authenticator:upstream_authenticator
                                ~allow_private:config.allow_private;
                            max_body = Proxy.default_max_body;
                            now = Ptime_clock.now;
                            limits = config.proxy_limits;
                            api_url;
                          }
                        in
                        let bound = Lwt_unix.getsockname fd in
                        Log.info (fun m ->
                            m "proxy listening on %s" (string_of_sockaddr bound));
                        on_ready (Proxy bound);
                        let public =
                          match config.proxy_public with
                          | Some _ as p -> p
                          | None ->
                              (match bound with
                              | Unix.ADDR_INET (a, _)
                                when a = Unix.inet_addr_any
                                     || a = Unix.inet6_addr_any ->
                                  Log.info (fun m ->
                                      m
                                        "proxy URLs name loopback: set \
                                         --proxy-public-address for agents on \
                                         other hosts or containers")
                              | _ -> ());
                              reachable bound
                        in
                        ([ ("proxy", Proxy.accept_loop cfg fd) ], public)
                  in
                  let api_task =
                    match api_fd with
                    | None -> []
                    | Some fd ->
                        let ctx : Api.t =
                          {
                            store;
                            dek;
                            proxy = proxy_addr;
                            scrypt = Crypto.default_scrypt;
                            now = Ptime_clock.now;
                            limiter = Keystile_web.Limiter.create ();
                            secure_cookies = config.secure_cookies;
                            oidc;
                            password_login = config.password_login;
                            max_sessions_per_agent =
                              config.max_sessions_per_agent;
                            oauth =
                              Proxy.oauth_http
                                ~authenticator:upstream_authenticator
                                ~allow_private:config.allow_private;
                            connect_callback;
                            api_url;
                          }
                        in
                        Option.iter
                          (fun (o : Api.oidc) ->
                            Log.info (fun m ->
                                m "logging in with OpenID Connect at %s"
                                  (Oidc.config o.client).issuer);
                            Lwt.async (fun () ->
                                let+ r =
                                  Oidc.discover o.client
                                    ~now:(Ptime_clock.now ())
                                in
                                match r with
                                | Ok () -> ()
                                | Error (`Unavailable e) ->
                                    Log.warn (fun m -> m "OpenID Connect: %s" e)))
                          oidc;
                        if not config.password_login then
                          Log.info (fun m ->
                              m "logging in with a password is off");
                        let app = Keystile_web.Web.handler ctx in
                        let trusted = config.trusted_proxies in
                        let socket_task =
                          match (socket_fd, config.web_socket) with
                          | Some sfd, Some w ->
                              Log.info (fun m -> m "API listening on %s" w.path);
                              [
                                ( "API socket",
                                  Web_listener.serve config.web_limits sfd
                                    (Keystile_web.Trusted_proxy
                                     .socket_middleware trusted
                                    @@ Keystile_web.Access_log.middleware @@ app
                                    ) );
                              ]
                          | _ -> []
                        in
                        let bound = Lwt_unix.getsockname fd in
                        Log.info (fun m ->
                            m "API listening on %s" (string_of_sockaddr bound));
                        on_ready (Api bound);
                        ( "API",
                          Web_listener.serve config.web_limits fd
                            (Keystile_web.Trusted_proxy.middleware trusted
                            @@ Keystile_web.Access_log.middleware @@ app) )
                        :: socket_task
                  in
                  run_until_one_stops ~stop
                    ((("log trimming", trim_loop store) :: proxy_task)
                    @ api_task))
            (fun () ->
              let+ () = close_all fds in
              match (socket_fd, config.web_socket) with
              | Ok (Some _), Some w -> Web_listener.remove_unix w.path
              | _ -> ()))
