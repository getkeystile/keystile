open Cmdliner
module Server = Keystile_server.Server

(* Secrets *)

let read_file path =
  match In_channel.with_open_bin path In_channel.input_all with
  | s ->
      let s =
        if String.ends_with ~suffix:"\n" s then
          String.sub s 0 (String.length s - 1)
        else s
      in
      let s =
        if String.ends_with ~suffix:"\r" s then
          String.sub s 0 (String.length s - 1)
        else s
      in
      Ok s
  | exception Sys_error e -> Error e

let read_secret_file path =
  Result.map_error (Output.failure "io_error") (read_file path)

let read_stdin_line label =
  match In_channel.input_line stdin with
  | Some s -> Ok s
  | None ->
      Error
        (Output.input_error "input_required"
           (Printf.sprintf "no %s on standard input" label))

(* Asks on the terminal, unless there is none or --no-input (or --json) says
   not to: then fails with [hint], which names the other ways to give it. *)
let prompt ~(mode : Output.mode) ~hint label =
  if mode.no_input || not (Unix.isatty Unix.stdin) then
    Error
      (Output.input_error ~hint "input_required"
         (Printf.sprintf "the %s is needed, and keystile does not ask for it %s"
            label
            (if mode.no_input then "with --no-input or --json"
             else "without a terminal")))
  else (
    Printf.printf "%s: %!" (String.capitalize_ascii label);
    let attrs = Unix.tcgetattr Unix.stdin in
    Unix.tcsetattr Unix.stdin Unix.TCSANOW { attrs with c_echo = false };
    let line =
      Fun.protect
        ~finally:(fun () ->
          Unix.tcsetattr Unix.stdin Unix.TCSANOW attrs;
          print_newline ())
        (fun () -> In_channel.input_line stdin)
    in
    match line with
    | Some s -> Ok s
    | None ->
        Error
          (Output.input_error "input_required"
             (Printf.sprintf "no %s given" label)))

let prompt_twice ~mode ~hint label =
  match prompt ~mode ~hint label with
  | Error e -> Error e
  | Ok a -> (
      match prompt ~mode ~hint ("repeat the " ^ label) with
      | Error e -> Error e
      | Ok b when a = b -> Ok a
      | Ok _ ->
          Error (Output.input_error "passwords_differ" "the passwords differ"))

(* Reads an environment variable that holds a secret, then empties it, so that
   child processes do not inherit it. OCaml cannot remove a variable. *)
let take_env name =
  match Sys.getenv_opt name with
  | Some v when v <> "" ->
      Unix.putenv name "";
      Some v
  | _ -> None

type secret_source = { file : string option; stdin : bool }

let master_password_hint =
  "give it with --master-password-file, --password-stdin or \
   KEYSTILE_MASTER_PASSWORD"

let master_password ?(confirm = false) ~mode { file; stdin } =
  match (take_env "KEYSTILE_MASTER_PASSWORD", file, stdin) with
  | _, Some f, _ -> read_secret_file f
  | _, None, true -> read_stdin_line "master password"
  | Some v, None, false -> Ok v
  | None, None, false ->
      let hint = master_password_hint in
      if confirm then prompt_twice ~mode ~hint "master password"
      else prompt ~mode ~hint "master password"

(* Arguments *)

let data_dir =
  let doc =
    "The directory of the database. Defaults to $(b,\\$XDG_DATA_HOME/keystile) \
     or $(b,~/.local/share/keystile)."
  in
  Term.map
    (function Some d -> d | None -> Server.default_data_dir ())
    Arg.(
      value
      & opt (some string) None
      & info [ "data-dir" ] ~docv:"DIR" ~doc
          ~env:(Cmd.Env.info "KEYSTILE_DATA_DIR"))

(* A PostgreSQL URL from --database-url-file or KEYSTILE_DATABASE_URL (which
   keystile then empties). The URL is never a flag's value, which other users
   could see in the process list. *)
let database_url_term
    ?(doc =
      "Use the PostgreSQL database whose URL ($(b,postgresql://...)) is in \
       $(docv), instead of the data directory.") () =
  let url_file =
    Arg.(
      value
      & opt (some file) None
      & info [ "database-url-file" ] ~docv:"FILE"
          ~doc:
            (doc
           ^ " The URL can also come from $(b,KEYSTILE_DATABASE_URL), which \
              keystile then empties."))
  in
  let make url_file =
    let from_env = take_env "KEYSTILE_DATABASE_URL" in
    let url =
      match (url_file, from_env) with
      | Some f, _ -> Result.map Option.some (read_secret_file f)
      | None, v -> Ok v
    in
    match url with
    | Error e -> Error e
    | Ok None -> Ok None
    | Ok (Some u) ->
        let u = Uri.of_string (String.trim u) in
        if Keystile_store.Store.is_postgres_url u then Ok (Some u)
        else
          Error
            (Output.input_error "usage"
               "the database URL must start with postgresql:// or postgres://")
  in
  Term.(const make $ url_file)

let database_url = database_url_term ()

(* Where the database is: the URL, or else the data directory. *)
let database =
  let make data_dir url =
    match url with
    | Error e -> Error e
    | Ok None -> Ok (Server.Data_dir data_dir)
    | Ok (Some u) -> Ok (Server.Url u)
  in
  Term.(const make $ data_dir $ database_url)

let secret_source =
  let file =
    Arg.(
      value
      & opt (some file) None
      & info [ "master-password-file" ] ~docv:"FILE"
          ~doc:"Read the master password from $(docv) (one line).")
  in
  let stdin =
    Arg.(
      value & flag
      & info [ "password-stdin" ]
          ~doc:"Read the master password from the first line of standard input.")
  in
  Term.(const (fun file stdin -> { file; stdin }) $ file $ stdin)

let verbose = Arg.(value & flag & info [ "v"; "verbose" ] ~doc:"Log more.")

let setup_logs ?(level = Logs.Info) verbose =
  Fmt_tty.setup_std_outputs ();
  Logs.set_reporter (Logs_fmt.reporter ());
  (* Only keystile's own sources log at the debug level. The others stay at
     [level], and so does one that a library adds later. *)
  Logs.set_level (Some level);
  if verbose then
    List.iter
      (fun s ->
        if String.starts_with ~prefix:"keystile." (Logs.Src.name s) then
          Logs.Src.set_level s (Some Logs.Debug))
      (Logs.Src.list ());
  (* Reading the system trust store warns about every odd certificate in it,
     such as a root with a negative serial number. x509's sources are
     x509.decoding and x509.validation. *)
  if not verbose then
    List.iter
      (fun s ->
        let n = Logs.Src.name s in
        if n = "x509" || String.starts_with ~prefix:"x509." n then
          Logs.Src.set_level s (Some Logs.Error))
      (Logs.Src.list ())

(* --json and --no-input, which every command but server takes. *)
let mode_term ?(json = true) () =
  let json_flag =
    if json then
      Arg.(
        value & flag
        & info [ "json" ]
            ~doc:
              ("Print one JSON object on standard output, with $(b,ok) and \
                $(b,data) or $(b,error), instead of text. Implies \
                $(b,--no-input). See " ^ Keystile.docs ^ "reference/cli/."))
    else Term.const false
  in
  let no_input =
    Arg.(
      value & flag
      & info [ "no-input" ]
          ~env:(Cmd.Env.info "KEYSTILE_NO_INPUT")
          ~doc:
            "Never ask on the terminal: fail with $(b,input_required) when a \
             password is not given otherwise.")
  in
  Term.(
    const (fun json no_input -> { Output.json; no_input = json || no_input })
    $ json_flag $ no_input)

(* Runs a command's term to its exit code. *)
let outcome ?json_to mode r = Output.finish ?json_to mode r
let lwt_failure p = Result.map_error (Output.failure "failed") (Lwt_main.run p)

let secret_doc =
  "The master password is read from $(b,--master-password-file), \
   $(b,--password-stdin), the environment variable \
   $(b,KEYSTILE_MASTER_PASSWORD) (which keystile then empties), or a prompt, \
   in this order."

(* keystile init *)

let init_cmd =
  let email =
    Arg.(
      required
      & opt (some string) None
      & info [ "email" ] ~docv:"EMAIL" ~doc:"The email of the first owner.")
  in
  let owner_file =
    Arg.(
      value
      & opt (some file) None
      & info [ "owner-password-file" ] ~docv:"FILE"
          ~doc:
            "Read the owner's password from $(docv). Otherwise it comes from \
             $(b,KEYSTILE_OWNER_PASSWORD) or a prompt.")
  in
  let run mode database source email owner_file =
    setup_logs false;
    outcome mode
      (let ( let* ) = Result.bind in
       let* database = database in
       let* master_password = master_password ~confirm:true ~mode source in
       let* owner_password =
         match (owner_file, take_env "KEYSTILE_OWNER_PASSWORD") with
         | Some f, _ -> read_secret_file f
         | None, Some v -> Ok v
         | None, None ->
             prompt_twice ~mode
               ~hint:
                 "give it with --owner-password-file or KEYSTILE_OWNER_PASSWORD"
               "owner password"
       in
       let* () =
         lwt_failure
           (Server.init ~database ~master_password ~email ~owner_password ())
       in
       let where =
         match database with
         | Server.Data_dir d -> ("data_dir", `String d)
         | Url _ -> ("database_url", `String (Server.describe database))
       in
       Ok
         ( `Assoc [ where ],
           fun () ->
             Printf.printf "Initialized keystile in %s.\n"
               (Server.describe database) ))
  in
  Cmd.v
    (Cmd.info "init" ~exits:Output.exits
       ~doc:"Create the database, the data key, the CA and the first owner."
       ~man:[ `S Manpage.s_description; `P secret_doc ])
    Term.(
      const run $ mode_term () $ database $ secret_source $ email $ owner_file)

(* keystile server *)

let sockaddr =
  let parse s =
    match String.rindex_opt s ':' with
    | None -> Error (`Msg "expected HOST:PORT")
    | Some i -> (
        let host = String.sub s 0 i
        and port = String.sub s (i + 1) (String.length s - i - 1) in
        let host =
          if String.length host >= 2 && host.[0] = '[' then
            String.sub host 1 (String.length host - 2)
          else host
        in
        match (Unix.inet_addr_of_string host, int_of_string_opt port) with
        | a, Some p when p >= 0 && p <= 65535 -> Ok (Unix.ADDR_INET (a, p))
        | _ -> Error (`Msg "expected an IP address and a port")
        | exception Failure _ ->
            Error (`Msg "expected an IP address and a port"))
  in
  let print ppf = function
    | Unix.ADDR_INET (a, p) ->
        Format.fprintf ppf "%s:%d" (Unix.string_of_inet_addr a) p
    | Unix.ADDR_UNIX p -> Format.pp_print_string ppf p
  in
  Arg.conv (parse, print)

(* A CIDR block, or one address. *)
let prefix =
  let parse s =
    Result.map_error
      (fun m -> `Msg m)
      (Keystile_proxy.Address.prefix_of_string s)
  in
  Arg.conv (parse, Ipaddr.Prefix.pp)

(* Logging in with an OpenID Connect provider, and turning passwords off. *)
let login_term =
  let opt ?env name ~docv ~doc =
    Arg.(
      value
      & opt (some string) None
      & info [ name ] ~docv ~doc ?env:(Option.map Cmd.Env.info env))
  in
  let public_url =
    opt "public-url" ~env:"KEYSTILE_PUBLIC_URL" ~docv:"URL"
      ~doc:
        "Where browsers reach the Web UI, such as \
         $(b,https://keystile.example.com). Needed with $(b,--oidc-issuer), \
         and to connect OAuth credentials: providers send browsers back to \
         $(i,URL)$(b,/oidc/callback) and $(i,URL)$(b,/oauth/callback). It is \
         also where the $(b,proposals_url) given to agents points; without it, \
         that is the address the Web API listens on, with 0.0.0.0 as \
         127.0.0.1."
  in
  let issuer =
    opt "oidc-issuer" ~env:"KEYSTILE_OIDC_ISSUER" ~docv:"URL"
      ~doc:
        "Let users log in to the Web UI with this OpenID Connect provider, \
         found by discovery. Only identities linked to a user get in, or, with \
         $(b,--oidc-create-users), those whose ID token has the claim of \
         $(b,--oidc-create-users-claim)."
  in
  let client_id =
    opt "oidc-client-id" ~env:"KEYSTILE_OIDC_CLIENT_ID" ~docv:"ID"
      ~doc:"keystile's client ID at the provider."
  in
  let secret_file =
    opt "oidc-client-secret-file" ~docv:"FILE"
      ~doc:
        "A file with keystile's client secret at the provider. Without it, \
         $(b,KEYSTILE_OIDC_CLIENT_SECRET), which keystile then empties; \
         without either, keystile is a public client and relies on PKCE."
  in
  let name =
    Arg.(
      value & opt string "OIDC"
      & info [ "oidc-name" ] ~docv:"NAME"
          ~doc:"The provider's name on the login page.")
  in
  let ca_file =
    opt "oidc-ca-file" ~docv:"FILE"
      ~doc:
        "Trust the certificates in this PEM file for the provider, instead of \
         the system's: for a provider with a private CA."
  in
  let no_password =
    Arg.(
      value & flag
      & info [ "no-password-login" ]
          ~env:(Cmd.Env.info "KEYSTILE_NO_PASSWORD_LOGIN")
          ~doc:
            "Refuse passwords: in the Web UI's login form and with HTTP Basic \
             for API tokens. Needs $(b,--oidc-issuer). To get back in when the \
             provider fails, restart without it.")
  in
  let create_users =
    Arg.(
      value & flag
      & info [ "oidc-create-users" ]
          ~env:(Cmd.Env.info "KEYSTILE_OIDC_CREATE_USERS")
          ~doc:
            "Create a user, with the instance role $(b,no-access), at the \
             first login of an identity at the provider that is linked to no \
             user, when its ID token has the claim of \
             $(b,--oidc-create-users-claim). Users are found by issuer and \
             subject, never by email. Needs $(b,--oidc-issuer) and \
             $(b,--oidc-create-users-claim).")
  in
  let create_users_claim =
    opt "oidc-create-users-claim" ~env:"KEYSTILE_OIDC_CREATE_USERS_CLAIM"
      ~docv:"NAME=VALUE"
      ~doc:
        "The claim that an ID token must have for $(b,--oidc-create-users) to \
         create its user: the top-level claim $(i,NAME) is the string \
         $(i,VALUE), or an array with it, compared byte for byte, such as \
         $(b,groups=keystile-users). $(i,VALUE) may have spaces and non-ASCII \
         letters, as in $(b,\"groups=開発チーム\"), but no control characters."
  in
  let make public_url issuer client_id secret_file name ca_file no_password
      create_users create_users_claim =
    let ( let* ) = Result.bind in
    let required flag = function
      | Some v when v <> "" -> Ok v
      | _ -> Error (flag ^ " is needed with --oidc-issuer")
    in
    let* oidc =
      match issuer with
      | None when create_users ->
          Error "--oidc-create-users needs --oidc-issuer"
      | None when create_users_claim <> None ->
          Error "--oidc-create-users-claim needs --oidc-issuer"
      | None -> Ok None
      | Some issuer ->
          let* public_url = required "--public-url" public_url in
          let* client_id = required "--oidc-client-id" client_id in
          let* client_secret =
            match secret_file with
            | Some f -> Result.map Option.some (read_file f)
            | None -> Ok (take_env "KEYSTILE_OIDC_CLIENT_SECRET")
          in
          Ok
            (Some
               {
                 Server.public_url;
                 issuer;
                 client_id;
                 client_secret;
                 name;
                 ca_file;
                 create_users;
                 create_users_claim;
               })
    in
    let public_url =
      match public_url with Some "" | None -> None | Some u -> Some u
    in
    Ok (public_url, oidc, not no_password)
  in
  Term.(
    const make $ public_url $ issuer $ client_id $ secret_file $ name $ ca_file
    $ no_password $ create_users $ create_users_claim)

(* The settings of keystile server, which keystile doctor checks too. *)
let server_config =
  let proxy_listen =
    Arg.(
      value
      & opt sockaddr (Unix.ADDR_INET (Unix.inet_addr_loopback, 14322))
      & info [ "proxy-listen" ] ~docv:"ADDR:PORT"
          ~doc:
            "Where the proxy listens. Agents reach it over plain HTTP, so keep \
             it on loopback or a trusted network.")
  in
  let proxy_public =
    let address =
      Arg.conv
        ( (fun s ->
            Result.map_error (fun e -> `Msg e) (Server.parse_proxy_address s)),
          fun ppf (host, port) ->
            if String.contains host ':' then
              Format.fprintf ppf "[%s]:%d" host port
            else Format.fprintf ppf "%s:%d" host port )
    in
    Arg.(
      value
      & opt (some address) None
      & info [ "proxy-public-address" ]
          ~env:(Cmd.Env.info "KEYSTILE_PROXY_PUBLIC_ADDRESS")
          ~docv:"HOST:PORT"
          ~doc:
            "Where agents reach the proxy, such as $(b,keystile:14322) on a \
             shared container network: the proxy URLs that keystile hands out \
             name it. Without it, they name $(b,--proxy-listen), with loopback \
             for 0.0.0.0 and ::.")
  in
  let no_proxy =
    Arg.(value & flag & info [ "no-proxy" ] ~doc:"Do not run the proxy.")
  in
  let listen =
    Arg.(
      value
      & opt sockaddr (Unix.ADDR_INET (Unix.inet_addr_loopback, 14321))
      & info [ "listen" ] ~docv:"ADDR:PORT" ~doc:"Where the Web API listens.")
  in
  let allow_private =
    Arg.(
      value
      & opt_all (list prefix) []
      & info
          [ "allow-private-upstream" ]
          ~docv:"CIDR"
          ~doc:
            "Let the proxy connect to the loopback, private and link-local \
             addresses in $(docv), a CIDR block such as 10.1.0.0/16 or one \
             address. Repeat the option, or separate blocks with commas. \
             0.0.0.0/0,::/0 allows them all. The proxy checks the address that \
             the host name resolves to.")
  in
  let secure_cookies =
    Arg.(
      value & flag
      & info [ "secure-cookies" ]
          ~doc:
            "Mark the Web UI's cookie Secure although keystile serves plain \
             HTTP: for a TLS reverse proxy in front of $(b,--listen).")
  in
  let listen_socket =
    Arg.(
      value
      & opt (some string) None
      & info [ "listen-socket" ] ~docv:"PATH"
          ~doc:
            "Also serve the Web API and UI on a Unix socket at $(i,PATH), for \
             a reverse proxy on the same machine. Its owner and group can \
             connect, and the client's address is read from \
             $(b,X-Forwarded-For) of every request on it.")
  in
  let listen_socket_group =
    Arg.(
      value
      & opt (some string) None
      & info [ "listen-socket-group" ] ~docv:"GROUP"
          ~doc:
            "The group of $(b,--listen-socket), such as the reverse proxy's. \
             keystile must be a member of it.")
  in
  let trusted_proxies =
    let prefix =
      Arg.conv
        ( (fun s ->
            Result.map_error
              (fun e -> `Msg e)
              (Keystile_web.Trusted_proxy.prefix_of_string s)),
          Ipaddr.Prefix.pp )
    in
    Arg.(
      value & opt_all prefix []
      & info [ "trusted-proxy" ] ~docv:"CIDR"
          ~doc:
            "A reverse proxy in front of $(b,--listen), by address or range, \
             such as $(b,10.0.0.0/8) for one on another machine; on the same \
             machine use $(b,--listen-socket). From it, the client's address \
             is read from $(b,X-Forwarded-For), so that the limits on failed \
             logins count each client. Repeat for more.")
  in
  let defaults = Keystile_proxy.Proxy.default_limits in
  let max_connections =
    Arg.(
      value
      & opt int defaults.max_connections
      & info
          [ "proxy-max-connections" ]
          ~docv:"N"
          ~doc:
            "How many agent connections the proxy serves at once. Further \
             connections wait until one closes. Keep it well under the limit \
             on open files ($(b,ulimit -n)): each connection uses two.")
  in
  let max_per_agent =
    Arg.(
      value
      & opt int defaults.max_connections_per_agent
      & info
          [ "proxy-max-connections-per-agent" ]
          ~docv:"N"
          ~doc:
            "How many connections one agent may have open at once, across all \
             of its sessions. One more is refused with 429.")
  in
  let max_sessions =
    Arg.(
      value
      & opt int Keystile_store.Store.max_active_sessions
      & info
          [ "max-sessions-per-agent" ]
          ~docv:"N"
          ~doc:
            "How many active sessions one agent may have at once, across all \
             of its vaults. One more is refused with 409.")
  in
  let auth_timeout =
    Arg.(
      value
      & opt float defaults.auth_timeout
      & info [ "proxy-auth-timeout" ] ~docv:"SECONDS"
          ~doc:
            "How long the proxy waits for the first request's headers on a new \
             connection, before the agent has shown a token.")
  in
  let header_timeout =
    Arg.(
      value
      & opt float defaults.header_timeout
      & info [ "proxy-header-timeout" ] ~docv:"SECONDS"
          ~doc:
            "How long the proxy waits for the next request's headers on an \
             open connection, and for the TLS handshake after CONNECT, before \
             it closes the connection.")
  in
  let response_timeout =
    Arg.(
      value
      & opt float defaults.response_timeout
      & info
          [ "proxy-response-timeout" ]
          ~docv:"SECONDS"
          ~doc:
            "How long the proxy waits for an upstream's response headers \
             before it answers 504. Response bodies, event streams and \
             WebSockets have no limit.")
  in
  let web_defaults = Keystile_server.Web_listener.default_limits in
  let web_max_connections =
    Arg.(
      value
      & opt int web_defaults.max_connections
      & info [ "web-max-connections" ] ~docv:"N"
          ~doc:
            "How many connections the Web API and UI serve at once. Further \
             connections wait until one closes.")
  in
  let web_request_timeout =
    Arg.(
      value
      & opt float web_defaults.request_timeout
      & info [ "web-request-timeout" ] ~docv:"SECONDS"
          ~doc:
            "How long the Web API and UI wait for a request to arrive and be \
             answered, from when the connection opens or from the previous \
             answer, before they close the connection.")
  in
  let make database listen listen_socket listen_socket_group proxy_listen
      proxy_public no_proxy allow_private secure_cookies trusted_proxies
      max_connections max_per_agent max_sessions auth_timeout header_timeout
      response_timeout web_max_connections web_request_timeout login =
    let positive name v =
      if v > 0. then Ok ()
      else Error (Output.input_error "usage" (name ^ " must be positive"))
    in
    let ( let* ) = Result.bind in
    let* database = database in
    let* () = positive "--proxy-max-connections" (float max_connections) in
    let* () =
      positive "--proxy-max-connections-per-agent" (float max_per_agent)
    in
    let* () = positive "--max-sessions-per-agent" (float max_sessions) in
    let* () = positive "--proxy-auth-timeout" auth_timeout in
    let* () = positive "--proxy-header-timeout" header_timeout in
    let* () = positive "--proxy-response-timeout" response_timeout in
    let* () = positive "--web-max-connections" (float web_max_connections) in
    let* () = positive "--web-request-timeout" web_request_timeout in
    let* public_url, oidc, password_login =
      Result.map_error (Output.input_error "usage") login
    in
    Ok
      {
        Server.database;
        api = Some listen;
        web_socket =
          Option.map
            (fun path -> { Server.path; group = listen_socket_group })
            listen_socket;
        proxy = (if no_proxy then None else Some proxy_listen);
        proxy_public;
        allow_private = List.concat allow_private;
        upstream_authenticator = None;
        resolve = None;
        secure_cookies;
        trusted_proxies;
        proxy_limits =
          {
            max_connections;
            max_connections_per_agent = max_per_agent;
            auth_timeout;
            header_timeout;
            response_timeout;
          };
        web_limits =
          {
            max_connections = web_max_connections;
            request_timeout = web_request_timeout;
          };
        oidc;
        password_login;
        max_sessions_per_agent = max_sessions;
        public_url;
      }
  in
  Term.(
    const make $ database $ listen $ listen_socket $ listen_socket_group
    $ proxy_listen $ proxy_public $ no_proxy $ allow_private $ secure_cookies
    $ trusted_proxies $ max_connections $ max_per_agent $ max_sessions
    $ auth_timeout $ header_timeout $ response_timeout $ web_max_connections
    $ web_request_timeout $ login_term)

let server_cmd =
  let run mode config source verbose =
    outcome mode
      (match config with
      | Error e -> Error e
      | Ok config -> (
          (* Dream sets its own reporter and level at its first message, unless
             it already has: let it now, so that keystile's stay. *)
          Dream.initialize_log ~backtraces:false ();
          setup_logs verbose;
          match master_password ~mode source with
          | Error e -> Error e
          | Ok master_password ->
              Result.map
                (fun () -> (`Null, ignore))
                (lwt_failure
                   (Server.serve config ~master_password ~on_ready:(fun _ -> ())))
          ))
  in
  Cmd.v
    (Cmd.info "server" ~exits:Output.exits ~doc:"Run the Web API and the proxy."
       ~man:[ `S Manpage.s_description; `P secret_doc ])
    Term.(
      const run $ mode_term ~json:false () $ server_config $ secret_source
      $ verbose)

(* keystile ca *)

let ca_cmd =
  let out =
    Arg.(
      value
      & opt (some string) None
      & info [ "o"; "output" ] ~docv:"FILE"
          ~doc:"Write the certificate to $(docv) instead of standard output.")
  in
  let run mode database out =
    setup_logs false;
    outcome mode
      (match
         Result.map
           (fun d -> Lwt_main.run (Server.with_store d Server.ca_pem))
           database
       with
      | Error e -> Error e
      | Ok (Error e) -> Error (Output.failure "failed" e)
      | Ok (Ok pem) -> (
          match out with
          | None ->
              Ok (`Assoc [ ("pem", `String pem) ], fun () -> print_string pem)
          | Some path -> (
              match
                Out_channel.with_open_bin path (fun oc -> output_string oc pem)
              with
              | () -> Ok (`Assoc [ ("path", `String path) ], ignore)
              | exception Sys_error e -> Error (Output.failure "io_error" e))))
  in
  Cmd.v
    (Cmd.info "ca" ~exits:Output.exits
       ~doc:
         "Print the CA certificate, for the trust store of agents that do not \
          run with $(b,keystile run).")
    Term.(const run $ mode_term () $ database $ out)

(* keystile migrate-db *)

let migrate_db_cmd =
  let dry_run =
    Arg.(
      value & flag
      & info [ "dry-run" ]
          ~doc:
            "Count the rows of each table in the data directory, and copy \
             nothing.")
  in
  let run mode data_dir url dry_run =
    setup_logs false;
    outcome mode
      (let ( let* ) = Result.bind in
       let* url = url in
       let* url =
         match url with
         | Some u -> Ok u
         | None ->
             Error
               (Output.input_error "usage"
                  "give the PostgreSQL database to copy to with \
                   --database-url-file or KEYSTILE_DATABASE_URL")
       in
       let* tables = lwt_failure (Server.migrate_db ~data_dir ~url ~dry_run) in
       let target = Server.describe (Url url) in
       let rows = List.fold_left (fun n (_, r) -> n + r) 0 tables in
       Ok
         ( `Assoc
             [
               ("from", `String data_dir);
               ("to", `String target);
               ("dry_run", `Bool dry_run);
               ("tables", `Assoc (List.map (fun (t, n) -> (t, `Int n)) tables));
             ],
           fun () ->
             List.iter (fun (t, n) -> Printf.printf "%-20s %d\n" t n) tables;
             if dry_run then
               Printf.printf "Would copy %d rows from %s to %s.\n" rows data_dir
                 target
             else
               Printf.printf "Copied %d rows from %s to %s.\n" rows data_dir
                 target ))
  in
  Cmd.v
    (Cmd.info "migrate-db" ~exits:Output.exits
       ~doc:
         "Copy the SQLite database of the data directory into an empty \
          PostgreSQL database."
       ~man:
         [
           `S Manpage.s_description;
           `P
             "Stop the server first: rows that it writes during the copy are \
              not copied. The data directory is read and not changed. The \
              PostgreSQL database must be empty; it gets the latest schema, \
              then every table, in one transaction. Encrypted values are \
              copied as they are, so the same master password unlocks the \
              copy, and keystile does not ask for it.";
         ])
    Term.(
      const run $ mode_term () $ data_dir
      $ database_url_term
          ~doc:
            "The PostgreSQL database to copy to, whose URL \
             ($(b,postgresql://...)) is in $(docv)."
          ()
      $ dry_run)

(* keystile run *)

let api_call = Api_client.call

(* Variables that the command must not inherit. *)
let secret_vars =
  [
    "KEYSTILE_TOKEN";
    "KEYSTILE_MASTER_PASSWORD";
    "KEYSTILE_OWNER_PASSWORD";
    "KEYSTILE_DATABASE_URL";
    "HTTPS_PROXY";
    "HTTP_PROXY";
    "https_proxy";
    "http_proxy";
    "ALL_PROXY";
    "all_proxy";
    "NO_PROXY";
    "no_proxy";
  ]

let child_env extra =
  let names = List.map fst extra @ secret_vars in
  let inherited =
    Array.to_list (Unix.environment ())
    |> List.filter (fun kv ->
        match String.index_opt kv '=' with
        | Some i -> not (List.mem (String.sub kv 0 i) names)
        | None -> true)
  in
  Array.of_list (inherited @ List.map (fun (k, v) -> k ^ "=" ^ v) extra)

let endpoint =
  Term.map
    (fun e ->
      if String.ends_with ~suffix:"/" e then String.sub e 0 (String.length e - 1)
      else e)
    Arg.(
      value
      & opt string "http://127.0.0.1:14321"
      & info [ "endpoint" ] ~docv:"URL" ~doc:"The Web API."
          ~env:(Cmd.Env.info "KEYSTILE_ENDPOINT"))

(* keystile run takes a run token only: the command it runs can read the
   environment that keystile run started with (/proc/PID/environ, ps -E), so
   a token there must not do more than create sessions of one agent. *)
let run_token () =
  let create =
    "create one on the agent's page, or with keystile run-token create"
  in
  match take_env "KEYSTILE_TOKEN" with
  | None ->
      Error
        (Output.input_error ~hint:create "input_required"
           "KEYSTILE_TOKEN must hold a run token (ks_run_...)")
  | Some t when Keystile_crypto.Crypto.token_kind t = Some Run -> Ok t
  | Some t when Keystile_crypto.Crypto.token_kind t = Some Api ->
      Error
        (Output.input_error
           ~hint:
             "give keystile run a run token (ks_run_...) instead: keystile \
              run-token create"
           "wrong_token_kind"
           "KEYSTILE_TOKEN holds an API token, which can do anything and which \
            the command could read")
  | Some _ ->
      Error
        (Output.input_error ~hint:create "wrong_token_kind"
           "KEYSTILE_TOKEN must hold a run token (ks_run_...)")

(* While the command runs, keystile run stays until it exits, so that it can
   revoke the session. The terminal sends SIGINT and SIGQUIT to the command
   too, so keystile ignores them. SIGHUP (the terminal closed) and SIGTERM
   may come to keystile alone, so it passes them on. *)
let ignored_signals = [ Sys.sigint; Sys.sigquit ]
let forwarded_signals = [ Sys.sighup; Sys.sigterm ]

let send_to_child pid signal =
  try Unix.kill pid signal with Unix.Unix_error _ -> ()

let handle_signals ~child ~received =
  let forward signal =
    received := Some signal;
    Option.iter (fun pid -> send_to_child pid signal) !child
  in
  (* A handler, not Signal_ignore, which the command would inherit. *)
  List.map
    (fun s -> (s, Sys.signal s (Sys.Signal_handle ignore)))
    ignored_signals
  @ List.map
      (fun s -> (s, Sys.signal s (Sys.Signal_handle forward)))
      forwarded_signals

let restore_signals previous =
  List.iter (fun (s, behavior) -> Sys.set_signal s behavior) previous

(* Before the command starts, any of these signals stops keystile run: it
   records the signal and wakes [notification]. Returns what was there. *)
let setup_signals ~received ~notification =
  let stop signal =
    if !received = None then received := Some signal;
    Lwt_unix.send_notification notification
  in
  List.map
    (fun s -> (s, Sys.signal s (Sys.Signal_handle stop)))
    (ignored_signals @ forwarded_signals)

(* The exit status of a shell for a command that ended this way. *)
let exit_code = function
  | Unix.WEXITED n -> n
  | Unix.WSIGNALED s | Unix.WSTOPPED s -> 128 + Sys.signal_to_int s

(* For an HTTPS Web API, the trust that keystile run starts with, before
   SSL_CERT_FILE points at keystile's CA: keystile doctor checks the session
   with it. The file named, or the system's trust written to a temporary file
   (whether to remove it). *)
let endpoint_trust endpoint =
  let set n =
    match Sys.getenv_opt n with Some v when v <> "" -> Some v | _ -> None
  in
  if not (String.starts_with ~prefix:"https://" endpoint) then (None, false)
  else
    match (set "SSL_CERT_FILE", set "NIX_SSL_CERT_FILE") with
    | Some f, _ | None, Some f -> (Some f, false)
    | None, None -> (
        match Ca_certs.trust_anchors () with
        | Error _ -> (None, false)
        | Ok pem -> (
            match
              let path = Filename.temp_file "keystile-endpoint-ca" ".pem" in
              Out_channel.with_open_bin path (fun oc -> output_string oc pem);
              path
            with
            | path -> (Some path, true)
            | exception Sys_error _ -> (None, false)))

let run_cmd =
  let agent =
    Arg.(
      value
      & opt (some string) None
      & info [ "agent" ] ~docv:"AGENT"
          ~doc:
            "The agent. The run token fixes it; if given, it must be the \
             token's.")
  in
  let vault =
    Arg.(
      value
      & opt (some string) None
      & info [ "vault" ] ~docv:"VAULT"
          ~doc:
            "The vault. The run token fixes it; if given, it must be the \
             token's.")
  in
  let ttl =
    Arg.(
      value
      & opt (some int) None
      & info [ "ttl" ] ~docv:"SECONDS"
          ~doc:
            "How long the session lasts (5 minutes to 7 days; 24 hours by \
             default).")
  in
  let label =
    Arg.(
      value
      & opt (some string) None
      & info [ "label" ] ~docv:"LABEL"
          ~doc:
            "A label for the session, such as a job's ID, shown with it and in \
             the request log: 1 to 64 characters of A-Z, a-z, 0-9 and -_.:/@=. \
             Do not put a secret in it.")
  in
  let ca_file =
    Arg.(
      value
      & opt (some string) None
      & info [ "ca-file" ] ~docv:"FILE"
          ~doc:
            "Where to write the CA certificate. By default, a temporary file \
             that is removed when the command exits.")
  in
  let print_env =
    Arg.(
      value & flag
      & info [ "print-env" ]
          ~doc:
            "Print the environment as shell exports instead of running a \
             command. The session then lasts until it expires or is revoked.")
  in
  let command = Arg.(value & pos_all string [] & info [] ~docv:"COMMAND") in
  let run mode agent vault ttl label endpoint ca_file print_env command =
    (* The command's own output should not be mixed with keystile's. *)
    setup_logs ~level:Logs.Warning false;
    (* Standard output is the command's, so keystile's JSON errors go to
       standard error, and its own exit codes are 125 to 127. *)
    let fail (e : Output.error) =
      Output.print_error ~json_to:stderr mode
        { e with exit = Output.exit_run_failure };
      Output.exit_run_failure
    in
    let ( let*? ) p f =
      Lwt.bind p (function Ok x -> f x | Error e -> Lwt.return (Error e))
    in
    match (run_token (), command, print_env) with
    | Error e, _, _ -> fail e
    | Ok _, [], false ->
        fail
          (Output.input_error "usage" "give a command to run, or --print-env")
    | Ok token, _, _ -> (
        let call = api_call ~endpoint ~token in
        (* The session, once the API has made it: revoked if keystile run
           fails before the command starts. *)
        let created_id = ref None in
        let revoke id =
          match Lwt_main.run (call `DELETE ("/api/v1/sessions/" ^ id) None) with
          | Ok _ -> ()
          | Error e ->
              Output.print_human_error
                {
                  e with
                  message = "could not revoke the session: " ^ e.message;
                }
        in
        (* Until the command starts, a signal stops keystile run, which
           revokes the session first. *)
        let received = ref None in
        let stopped, stop = Lwt.wait () in
        let notification =
          Lwt_unix.make_notification (fun () ->
              if Lwt.is_sleeping stopped then Lwt.wakeup_later stop ())
        in
        let original = setup_signals ~received ~notification in
        let prepared =
          let body =
            Yojson.Safe.to_string
              (`Assoc
                 (List.filter_map
                    (fun (k, v) -> Option.map (fun v -> (k, v)) v)
                    [
                      ("agent", Option.map (fun a -> `String a) agent);
                      ("vault", Option.map (fun v -> `String v) vault);
                      ("ttl_seconds", Option.map (fun t -> `Int t) ttl);
                      ("label", Option.map (fun l -> `String l) label);
                    ]))
          in
          let*? created = call `POST "/api/v1/sessions" (Some body) in
          let get k =
            match Yojson.Safe.from_string created with
            | j -> Yojson.Safe.Util.(member k j |> to_string_option)
            | exception _ -> None
          in
          created_id := get "id";
          match (get "id", get "proxy_url") with
          | Some id, Some proxy_url -> (
              let*? pem = call `GET "/api/v1/ca.pem" None in
              match
                let path, temporary =
                  match ca_file with
                  | Some p -> (p, false)
                  | None -> (Filename.temp_file "keystile-ca" ".pem", true)
                in
                Out_channel.with_open_gen
                  [ Open_wronly; Open_creat; Open_trunc; Open_binary ]
                  0o600 path (fun oc -> output_string oc pem);
                (path, temporary)
              with
              | path, temporary ->
                  Lwt.return
                    (Ok (id, get "expires_at", proxy_url, path, temporary))
              | exception Sys_error e ->
                  Lwt.return (Error (Output.failure "io_error" e)))
          | _ ->
              Lwt.return
                (Error
                   (Output.failure "failed"
                      "the API did not return a session with a proxy URL"))
        in
        let result =
          Lwt_main.run
            (Lwt.pick
               [
                 prepared;
                 Lwt.map
                   (fun () -> Error (Output.failure "failed" "stopped"))
                   stopped;
               ])
        in
        Lwt_unix.stop_notification notification;
        match (result, !received) with
        | result, Some signal ->
            Option.iter revoke !created_id;
            (match result with
            | Ok (_, _, _, path, true) -> (
                try Sys.remove path with Sys_error _ -> ())
            | _ -> ());
            restore_signals original;
            128 + Sys.signal_to_int signal
        | Error e, None ->
            restore_signals original;
            let code = fail e in
            Option.iter revoke !created_id;
            code
        | Ok (id, expires_at, proxy_url, path, temporary), None -> (
            (* The Web API's address, for keystile doctor and for
               GET /api/v1/session; not a secret. *)
            let endpoint_ca, endpoint_ca_temporary = endpoint_trust endpoint in
            (* The agent reaches the Web API directly: through the proxy, it
               would be refused as a host that no service names. *)
            let api_host = Option.to_list (Uri.host (Uri.of_string endpoint)) in
            let env =
              Keystile_core.Proxy_env.vars ~no_proxy:api_host ~proxy_url
                ~ca_file:path ()
              @ [ ("KEYSTILE_ENDPOINT", Api_client.without_userinfo endpoint) ]
              @
              match endpoint_ca with
              | Some f -> [ ("KEYSTILE_ENDPOINT_CA_FILE", f) ]
              | None -> []
            in
            if print_env then (
              restore_signals original;
              outcome mode
                (Ok
                   ( `Assoc
                       ([
                          ("session_id", `String id);
                          ( "env",
                            `Assoc (List.map (fun (k, v) -> (k, `String v)) env)
                          );
                        ]
                       @
                       match expires_at with
                       | Some t -> [ ("expires_at", `String t) ]
                       | None -> []),
                     fun () ->
                       List.iter print_endline
                         (Keystile_core.Proxy_env.export_lines env) )))
            else
              let prog = List.hd command in
              let child = ref None in
              ignore (handle_signals ~child ~received);
              let status =
                match
                  Unix.create_process_env prog (Array.of_list command)
                    (child_env env) Unix.stdin Unix.stdout Unix.stderr
                with
                | exception Unix.Unix_error (e, _, _) ->
                    let code, exit =
                      if e = Unix.ENOENT then
                        ("command_not_found", Output.exit_not_found)
                      else ("cannot_run", Output.exit_cannot_run)
                    in
                    Error
                      {
                        (Output.failure code
                           (Printf.sprintf "cannot run %s: %s" prog
                              (Unix.error_message e)))
                        with
                        exit;
                      }
                | pid ->
                    child := Some pid;
                    (* A signal that came before the command started. *)
                    Option.iter (send_to_child pid) !received;
                    let rec wait () =
                      match Unix.waitpid [] pid with
                      | _, st -> st
                      | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
                    in
                    let st = wait () in
                    (* The pid may be reused once the command is reaped. *)
                    child := None;
                    Ok st
              in
              revoke id;
              let remove p = try Sys.remove p with Sys_error _ -> () in
              if temporary then remove path;
              if endpoint_ca_temporary then Option.iter remove endpoint_ca;
              restore_signals original;
              match status with
              | Error e ->
                  Output.print_error ~json_to:stderr mode e;
                  e.exit
              | Ok st -> exit_code st))
  in
  Cmd.v
    (Cmd.info "run" ~exits:Output.run_exits
       ~doc:
         "Run a command with a new session of an agent on a vault, and the \
          proxy environment; revoke the session when it exits."
       ~man:
         [
           `S Manpage.s_description;
           `P
             "The session is created through the Web API with the run token in \
              $(b,KEYSTILE_TOKEN) ($(b,ks_run_...)): it can only create \
              sessions of one agent on one vault, and revoke them. keystile \
              run refuses an API token. It removes $(b,KEYSTILE_TOKEN) from \
              the command's environment, but the command can still read the \
              environment that keystile run started with, and the shell that \
              started it, when it runs as the same user. So the command can \
              create sessions of its agent until the run token is revoked; \
              revoking the run token also revokes its sessions.";
           `P
             "Create a run token on the agent's page of the Web UI, or with \
              $(b,keystile run-token create).";
           `P
             "The command gets the proxy variables, and the Web API's address \
              in $(b,KEYSTILE_ENDPOINT), for $(b,GET /api/v1/session) and \
              $(b,keystile doctor).";
           `P
             "For an HTTPS Web API, it also gets the trust that keystile run \
              started with in $(b,KEYSTILE_ENDPOINT_CA_FILE): the file in \
              $(b,SSL_CERT_FILE) or $(b,NIX_SSL_CERT_FILE), or the system's \
              trust in a temporary file. $(b,keystile doctor) calls the Web \
              API with it, since $(b,SSL_CERT_FILE) then names keystile's CA.";
           `P
             "SIGHUP and SIGTERM are passed to the command; keystile waits for \
              it to exit before revoking the session. The exit status is the \
              command's, or 128 plus the signal number if a signal ended it.";
           `P
             "keystile's own errors exit with 125, or 126 and 127 when the \
              command cannot run or is not found. With $(b,--json), they are \
              printed as JSON on standard error, since standard output is the \
              command's; with $(b,--print-env), the environment is printed as \
              JSON on standard output.";
         ])
    Term.(
      const run $ mode_term () $ agent $ vault $ ttl $ label $ endpoint
      $ ca_file $ print_env $ command)

(* keystile run-token *)

let api_token_hint =
  "create an API token on your account page of the Web UI, or with POST \
   /api/v1/tokens, and give it in KEYSTILE_TOKEN"

let api_token () =
  match take_env "KEYSTILE_TOKEN" with
  | Some t when Keystile_crypto.Crypto.token_kind t = Some Api -> Ok t
  | None ->
      Error
        (Output.input_error ~hint:api_token_hint "input_required"
           "KEYSTILE_TOKEN must hold an API token (ks_api_...)")
  | Some _ ->
      Error
        (Output.input_error ~hint:api_token_hint "wrong_token_kind"
           "KEYSTILE_TOKEN must hold an API token (ks_api_...)")

(* Calls the Web API with the API token; [respond] turns the answer (null
   when empty) into the command's result. *)
let with_api mode endpoint request respond =
  setup_logs ~level:Logs.Warning false;
  outcome mode
    (match api_token () with
    | Error e -> Error e
    | Ok token -> (
        match Lwt_main.run (request (api_call ~endpoint ~token)) with
        | Error e -> Error e
        | Ok "" -> Ok (respond `Null)
        | Ok body -> (
            match Yojson.Safe.from_string body with
            | j -> Ok (respond j)
            | exception Yojson.Json_error _ ->
                Error (Output.failure "failed" "the API did not answer JSON"))))

let json_string k j =
  match Yojson.Safe.Util.member k j with `String s -> s | _ -> "-"

let run_token_create_cmd =
  let req name =
    Arg.(
      required
      & opt (some string) None
      & info [ name ] ~docv:(String.uppercase_ascii name))
  in
  (* Up to the days whose seconds are still an int; the server knows the last
     one that a time can have. *)
  let days_conv =
    let parse s =
      match int_of_string_opt s with
      | Some d when 1 <= d && d <= max_int / 86400 -> Ok d
      | _ ->
          Error
            (Printf.sprintf
               "invalid value %s, expected a whole number of days, 1 or more" s)
    in
    Arg.conv' ~docv:"DAYS" (parse, Format.pp_print_int)
  in
  let days =
    Arg.(
      value
      & opt (some days_conv) None
      & info [ "expires-in-days" ] ~docv:"DAYS"
          ~doc:"Expire after $(docv) days. By default, it does not expire.")
  in
  let run mode endpoint name agent vault days =
    with_api mode endpoint
      (fun call ->
        let body =
          `Assoc
            ([
               ("name", `String name);
               ("agent", `String agent);
               ("vault", `String vault);
             ]
            @
            match days with
            | Some d -> [ ("expires_in_seconds", `Int (d * 86400)) ]
            | None -> [])
        in
        call `POST "/api/v1/run-tokens" (Some (Yojson.Safe.to_string body)))
      (fun created ->
        (created, fun () -> print_endline (json_string "token" created)))
  in
  Cmd.v
    (Cmd.info "create" ~exits:Output.exits
       ~doc:
         "Create a run token for $(b,keystile run) and print it. It can only \
          create sessions of the agent on the vault. With $(b,--json), the \
          token is in $(b,data.token).")
    Term.(
      const run $ mode_term () $ endpoint $ req "name" $ req "agent"
      $ req "vault" $ days)

let run_token_list_cmd =
  let agent =
    Arg.(
      value
      & opt (some string) None
      & info [ "agent" ] ~docv:"AGENT" ~doc:"Only the tokens of $(docv).")
  in
  let run mode endpoint agent =
    let query =
      match agent with
      | Some a -> "?limit=1000&agent=" ^ Uri.pct_encode a
      | None -> "?limit=1000"
    in
    with_api mode endpoint
      (fun call -> call `GET ("/api/v1/run-tokens" ^ query) None)
      (fun page ->
        let items =
          match Yojson.Safe.Util.member "items" page with
          | `List l -> l
          | _ -> []
        in
        ( `Assoc [ ("items", `List items) ],
          fun () ->
            List.iter
              (fun j ->
                Printf.printf "%s\t%s\t%s\t%s\t%s\n" (json_string "id" j)
                  (json_string "name" j) (json_string "agent" j)
                  (json_string "vault" j)
                  (json_string "expires_at" j))
              items ))
  in
  Cmd.v
    (Cmd.info "list" ~exits:Output.exits
       ~doc:
         "List run tokens: id, name, agent, vault and expiry, by tabs; with \
          $(b,--json), in $(b,data.items).")
    Term.(const run $ mode_term () $ endpoint $ agent)

let run_token_revoke_cmd =
  let id = Arg.(required & pos 0 (some string) None & info [] ~docv:"ID") in
  let run mode endpoint id =
    with_api mode endpoint
      (fun call ->
        call `DELETE ("/api/v1/run-tokens/" ^ Uri.pct_encode id) None)
      (fun _ -> (`Assoc [ ("id", `String id) ], ignore))
  in
  Cmd.v
    (Cmd.info "revoke" ~exits:Output.exits
       ~doc:"Revoke a run token, and the active sessions that it created.")
    Term.(const run $ mode_term () $ endpoint $ id)

let run_token_cmd =
  Cmd.group
    (Cmd.info "run-token" ~exits:Output.exits
       ~doc:"Manage the run tokens of $(b,keystile run)."
       ~man:
         [
           `S Manpage.s_description;
           `P
             "These commands use the Web API with the API token in \
              $(b,KEYSTILE_TOKEN).";
         ])
    [ run_token_create_cmd; run_token_list_cmd; run_token_revoke_cmd ]

(* keystile doctor *)

let doctor_cmd =
  let side =
    Arg.(
      value
      & vflag `Auto
          [
            ( `Agent,
              info [ "agent" ]
                ~doc:
                  "Check the agent's side: the environment that $(b,keystile \
                   run) sets, the proxy, the session and the CA." );
            ( `Server,
              info [ "server" ]
                ~doc:
                  "Check the server's side: the data directory, the database, \
                   the CA, the addresses and the OpenID Connect provider." );
          ])
  in
  let run mode side endpoint config source =
    setup_logs ~level:Logs.Error false;
    let side =
      match side with
      | `Auto -> if Doctor.is_agent () then `Agent else `Server
      | (`Agent | `Server) as s -> s
    in
    let checks =
      match side with
      | `Agent -> Ok ("agent", Lwt_main.run (Doctor.agent_checks ~endpoint))
      | `Server -> (
          match config with
          | Error e -> Error e
          | Ok config -> (
              (* Checked only when given: doctor never asks for it. *)
              let given =
                match
                  ( take_env "KEYSTILE_MASTER_PASSWORD",
                    source.file,
                    source.stdin )
                with
                | _, Some f, _ -> Result.map Option.some (read_secret_file f)
                | _, None, true ->
                    Result.map Option.some (read_stdin_line "master password")
                | Some v, None, false -> Ok (Some v)
                | None, None, false -> Ok None
              in
              match given with
              | Error e -> Error e
              | Ok master_password ->
                  Ok
                    ( "server",
                      Lwt_main.run
                        (Doctor.server_checks config ~master_password) )))
    in
    let code =
      outcome mode
        (Result.map
           (fun (side, checks) ->
             (Doctor.data side checks, fun () -> Doctor.print_human checks))
           checks)
    in
    match checks with
    | Ok (_, checks) when code = Output.exit_ok && Doctor.count Fail checks > 0
      ->
        Output.exit_checks_failed
    | _ -> code
  in
  Cmd.v
    (Cmd.info "doctor" ~exits:Output.doctor_exits
       ~doc:"Check the setup, and say how to fix what is wrong."
       ~man:
         [
           `S Manpage.s_description;
           `P
             "Under $(b,keystile run) (a session token in $(b,HTTPS_PROXY)), \
              it checks the agent's side; otherwise the server's, with the \
              same options as $(b,keystile server). It changes nothing and \
              prints no secret. The master password is checked only when it is \
              given, as to $(b,keystile server); doctor never asks for it.";
           `P
             "Each check passes, warns, fails or is skipped, with a fix. The \
              exit code is 3 when a check fails, 0 otherwise.";
         ])
    Term.(
      const run $ mode_term () $ side $ endpoint $ server_config $ secret_source)

(* keystile skills *)

let skills_add_cmd =
  let dir =
    Arg.(
      value & opt dir "."
      & info [ "dir" ] ~docv:"DIR"
          ~doc:"The project to add the skills to. Defaults to this directory.")
  in
  let force =
    Arg.(
      value & flag
      & info [ "force" ]
          ~doc:"Replace skills that were changed since keystile wrote them.")
  in
  let names =
    Arg.(
      value & pos_all string []
      & info [] ~docv:"NAME" ~doc:"The skills to add. Defaults to both.")
  in
  let run mode dir force names = outcome mode (Skills.add ~dir ~force ~names) in
  Cmd.v
    (Cmd.info "add" ~exits:Output.exits
       ~doc:
         "Add the agent skills of this keystile to a project: \
          $(b,keystile-agent), for agents that run behind keystile, and \
          $(b,keystile-setup), for agents that help set it up."
       ~man:
         [
           `S Manpage.s_description;
           `P
             "Writes $(i,DIR)$(b,/.agents/skills/)$(i,NAME)$(b,/SKILL.md), and \
              the same under $(b,.claude/skills/) when $(i,DIR) has \
              $(b,.claude/) or $(b,claude) is on the $(b,PATH). Run it again \
              after updating keystile.";
           `P
             "Each file records the version of keystile and a hash of the \
              skill. A skill that was changed since is not replaced, unless \
              $(b,--force) is given: the command fails with \
              $(b,skill_modified) and writes nothing. It talks to no server.";
           `P "It refuses to write through a symbolic link below $(i,DIR).";
         ])
    Term.(const run $ mode_term () $ dir $ force $ names)

let skills_cmd =
  Cmd.group
    (Cmd.info "skills" ~exits:Output.exits
       ~doc:"The agent skills that come with keystile.")
    [ skills_add_cmd ]

(* Errors on the command line, such as an unknown option, are usage errors:
   with --json they are JSON too. keystile run keeps the other exit codes for
   its command. *)
let () =
  let info =
    Cmd.info "keystile" ~exits:Output.doctor_exits ~version:Keystile.version
      ~doc:"Keep credentials away from AI agents."
  in
  let cmd =
    Cmd.group info
      [
        init_cmd;
        server_cmd;
        run_cmd;
        run_token_cmd;
        ca_cmd;
        migrate_db_cmd;
        doctor_cmd;
        skills_cmd;
      ]
  in
  let argv = Sys.argv in
  let is_run = Array.length argv > 1 && argv.(1) = "run" in
  (* Options after "--" belong to keystile run's command. *)
  let json =
    let rec go i =
      i < Array.length argv
      && argv.(i) <> "--"
      && (argv.(i) = "--json" || go (i + 1))
    in
    go 1
  in
  let buf = Buffer.create 256 in
  let err = Format.formatter_of_buffer buf in
  let result = Cmd.eval_value ~err cmd in
  Format.pp_print_flush err ();
  let failed exit code =
    (* cmdliner's message without colours, usage lines and "keystile: ". *)
    let plain =
      let b = Buffer.create 256 and escape = ref false in
      String.iter
        (fun c ->
          if !escape then escape := c <> 'm'
          else if c = '\027' then escape := true
          else Buffer.add_char b c)
        (Buffer.contents buf);
      Buffer.contents b
    in
    (* The line after "keystile: ", and the indented lines that cmdliner
       wraps it onto, joined again. *)
    let message =
      let prefix = "keystile: " in
      let indented l = l <> "" && (l.[0] = ' ' || l.[0] = '\t') in
      let rec more = function
        | l :: rest when indented l -> String.trim l :: more rest
        | _ -> []
      in
      let rec find = function
        | [] -> String.trim plain
        | l :: rest when String.starts_with ~prefix l ->
            let first =
              String.sub l (String.length prefix)
                (String.length l - String.length prefix)
            in
            String.concat " " (String.trim first :: more rest)
        | _ :: rest -> find rest
      in
      find (String.split_on_char '\n' plain)
    in
    prerr_string (Buffer.contents buf);
    if json then
      Output.print_json
        (if is_run then stderr else stdout)
        (`Assoc
           [
             ("ok", `Bool false);
             ( "error",
               Output.error_json { (Output.input_error code message) with exit }
             );
           ]);
    exit
  in
  exit
    (match result with
    | Ok (`Ok code) -> code
    | Ok (`Help | `Version) -> Output.exit_ok
    (* Terms return exit codes, so cmdliner's own errors are parse errors. *)
    | Error (`Parse | `Term) ->
        failed
          (if is_run then Output.exit_run_failure else Output.exit_input)
          "usage"
    | Error `Exn ->
        failed
          (if is_run then Output.exit_run_failure else Output.exit_failure)
          "failed")
