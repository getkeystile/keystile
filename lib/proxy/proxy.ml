open Lwt.Syntax
open Keystile_core
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto
module Ca = Keystile_ca.Ca
module Http_client = Keystile_http_client.Http_client
module Client_tls = Keystile_http_client.Client_tls
module Ic = Cohttp_lwt_unix.Private.Input_channel
module Req = Cohttp_lwt_unix.Request
module Resp = Cohttp_lwt_unix.Response
module Header = Cohttp.Header

let src = Logs.Src.create "keystile.proxy" ~doc:"keystile proxy"

module Log = (val Logs.src_log src : Logs.LOG)

type limits = {
  max_connections : int;
  max_connections_per_agent : int;
  auth_timeout : float;
  header_timeout : float;
  response_timeout : float;
}

let default_limits =
  {
    max_connections = 100;
    max_connections_per_agent = 64;
    auth_timeout = 10.;
    header_timeout = 60.;
    response_timeout = 600.;
  }

type config = {
  store : Store.t;
  dek : Crypto.key;
  ca : Ca.t;
  upstream_authenticator : X509.Authenticator.t;
  allow_private : Ipaddr.Prefix.t list;
  resolve : string -> Ipaddr.t list Lwt.t;
  oauth : Keystile_oauth.Oauth.http;
  max_body : int;
  now : unit -> Ptime.t;
  limits : limits;
  api_url : string option;
}

let default_max_body = 1024 * 1024
let connect_timeout = 30.

let dedup l =
  List.fold_left (fun acc x -> if List.mem x acc then acc else x :: acc) [] l
  |> List.rev

let system_resolve host =
  Lwt.catch
    (fun () ->
      let+ infos =
        Lwt_unix.getaddrinfo host "" [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
      in
      List.filter_map
        (fun (i : Unix.addr_info) ->
          match i.ai_addr with
          | Unix.ADDR_INET (a, _) -> Some (Ipaddr_unix.of_inet_addr a)
          | Unix.ADDR_UNIX _ -> None)
        infos
      |> dedup)
    (fun _ -> Lwt.return [])

let system_authenticator () =
  match Ca_certs.authenticator () with
  | Ok a -> Ok a
  | Error (`Msg m) -> Error m

let ignore_errors f = Lwt.catch f (fun _ -> Lwt.return_unit)

(* A connection: the input side keeps cohttp's buffer, so that bytes read
   ahead are not lost when the connection is relayed after an upgrade.
   [count] counts the bytes read from the other side, so that what cohttp
   reads up to a line break (the head of a response, a chunk's size line, a
   trailer) can be limited: it has no limit of its own. *)
type conn = {
  ic : Ic.t;
  oc : Lwt_io.output_channel;
  count : Http_client.counter;
}

let conn_of (ic, oc) =
  let count = { Http_client.read = 0; limit = max_int; whole = false } in
  { ic = Ic.create (Http_client.limited count ic); oc; count }

(* Sessions and agent tokens *)

(* What a request came with: a session, of one vault, or an agent token, of
   the vault that the proxy URL names. *)
type via =
  | Session of { id : string; label : string option }
  | Agent_token of { id : string; name : string }

type session = {
  token_hash : string;
  via : via;
  agent_id : string;
  agent_name : string;
  vault : Store.vault;
}

let of_usable token_hash (u : Store.usable) =
  {
    token_hash;
    via = Session { id = u.session_id; label = u.label };
    agent_id = u.agent_id;
    agent_name = u.agent_name;
    vault = u.vault;
  }

let of_agent_use token_hash (u : Store.agent_use) =
  {
    token_hash;
    via = Agent_token { id = u.token_id; name = u.token_name };
    agent_id = u.agent_id;
    agent_name = u.agent_name;
    vault = u.vault;
  }

let lookup_failed what e =
  Log.err (fun m -> m "%s lookup: %s" what (Store.error_message e));
  None

let find_session cfg ~token_hash =
  let+ r = Store.find_usable_session cfg.store ~token_hash ~now:(cfg.now ()) in
  match r with
  | Ok u -> Option.map (of_usable token_hash) u
  | Error e -> lookup_failed "session" e

(* An agent token is looked up with the vault: a vault that does not exist,
   one the agent has no access to and a token that is not valid all give
   [None], and so the same 407. *)
let find_agent_token ?(touch = false) cfg ~token_hash ~vault =
  let now = cfg.now () in
  let* r = Store.find_agent_use cfg.store ~token_hash ~vault ~now in
  match r with
  | Ok None -> Lwt.return_none
  | Ok (Some u) ->
      let+ () =
        if touch then
          let+ t = Store.touch_agent_token cfg.store u ~now in
          Result.iter_error
            (fun e ->
              Log.warn (fun m ->
                  m "agent token last use: %s" (Store.error_message e)))
            t
        else Lwt.return_unit
      in
      Some (of_agent_use token_hash u)
  | Error e -> Lwt.return (lookup_failed "agent token" e)

let authenticate cfg headers =
  match
    Option.bind (Header.get headers "proxy-authorization") Proxy_auth.parse
  with
  | None -> Lwt.return_none
  | Some { token; vault } -> (
      let token_hash = Crypto.hash_token token in
      match (Crypto.token_kind token, vault) with
      | Some Crypto.Proxy_session, _ -> (
          let+ s = find_session cfg ~token_hash in
          match (s, vault) with
          | Some s, Some name when name <> s.vault.name -> None
          | s, _ -> s)
      | Some Crypto.Agent, Some vault ->
          find_agent_token ~touch:true cfg ~token_hash ~vault
      | _ -> Lwt.return_none)

(* The session or agent token checked again, before each request. An agent
   token records its use here too: a tunnel may carry requests for hours
   after its CONNECT. *)
let recheck cfg s =
  match s.via with
  | Session _ -> find_session cfg ~token_hash:s.token_hash
  | Agent_token _ ->
      find_agent_token ~touch:true cfg ~token_hash:s.token_hash
        ~vault:s.vault.name

let services cfg ~vault_id =
  let+ r = Store.proxy_services cfg.store ~vault_id in
  Result.map_error Store.error_message r

let oauth_http ~authenticator ~allow_private =
  Keystile_oauth.Oauth.http ~authenticator
    ~allow_address:(Address.allowed ~allow:allow_private)
    ()

(* The values of [keys], each refreshed first if it is an OAuth credential
   whose access token is about to expire. *)
let load_values cfg ~vault_id keys =
  let refresh =
    {
      Refresh.store = cfg.store;
      dek = cfg.dek;
      http = cfg.oauth;
      now = cfg.now;
    }
  in
  Lwt_list.fold_left_s
    (fun acc key ->
      match acc with
      | Error _ -> Lwt.return acc
      | Ok l -> (
          let* fresh = Refresh.ensure refresh ~vault_id ~key in
          match fresh with
          | Error Refresh.Failed ->
              Lwt.return
                (Error
                   ( Error.Credential_refresh_failed,
                     Printf.sprintf "credential %s could not be refreshed" key
                   ))
          | Error (Refresh.Store m) ->
              Lwt.return (Error (Error.Credential_error, m))
          | Ok () -> (
              let+ r =
                Store.get_credential_ciphertext cfg.store ~vault_id ~key
              in
              let fail m = Error (Error.Credential_error, m) in
              match r with
              | Ok (Some c) -> (
                  let context = Store.credential_context ~vault_id ~key in
                  match Crypto.open_ cfg.dek ~context c with
                  | Ok v -> Ok ((key, v) :: l)
                  | Error _ ->
                      fail (Printf.sprintf "credential %s cannot be opened" key)
                  )
              | Ok None ->
                  fail (Printf.sprintf "credential %s does not exist" key)
              | Error e -> fail (Store.error_message e))))
    (Ok []) keys

(* Responses that keystile writes itself *)

let write_simple oc ~status ~headers body =
  let headers =
    Header.of_list
      (headers @ [ ("content-length", string_of_int (String.length body)) ])
  in
  let resp : Http.Response.t =
    { headers; version = `HTTP_1_1; status = Cohttp.Code.status_of_code status }
  in
  let* () = Resp.write_header resp oc in
  let* () = Lwt_io.write oc body in
  Lwt_io.flush oc

let send_error ?(extra = []) ?proposals_url conn err ~message ~host ~vault =
  write_simple conn.oc ~status:(Error.status err)
    ~headers:
      ([
         ("content-type", "application/json");
         ("x-keystile-error", Error.code err);
         ("connection", "close");
       ]
      @ extra)
    (Error.body ?proposals_url err ~message ~host ~vault)

(* Where the agent can propose a service for a host that its vault refuses:
   only when the vault takes proposals, and for a session: proposals are sent
   with a session token. *)
let proposals_url cfg session =
  let vault = session.vault in
  if
    vault.proposals_enabled
    && match session.via with Session _ -> true | Agent_token _ -> false
  then Option.map (fun u -> u ^ "/api/v1/session/proposals") cfg.api_url
  else None

let send_proxy_auth_required conn message =
  send_error conn Error.Proxy_auth_required ~message ~host:None ~vault:None
    ~extra:[ ("proxy-authenticate", "Basic realm=\"keystile\"") ]

(* The request log *)

type result_log = {
  decision : string;
  service_name : string option;
  keys : string list;
  status : int;
  upstream_status : int option;
  error : string option;
  request_bytes : int;
  response_bytes : int;
}

let result_log ~decision ~status =
  {
    decision;
    service_name = None;
    keys = [];
    status;
    upstream_status = None;
    error = None;
    request_bytes = 0;
    response_bytes = 0;
  }

let write_log cfg s ~started ~meth ~scheme ~(target : Target.t) ~path r =
  let elapsed = Ptime.diff (cfg.now ()) started in
  let entry : Store.log_entry =
    {
      log_id = 0;
      time = started;
      vault_id = s.vault.id;
      agent_name = s.agent_name;
      session_id =
        (match s.via with
        | Session { id; _ } -> Some id
        | Agent_token _ -> None);
      session_label =
        (match s.via with
        | Session { label; _ } -> label
        | Agent_token _ -> None);
      meth;
      scheme;
      host = target.host;
      port = target.port;
      path;
      service_name = r.service_name;
      decision = r.decision;
      credential_keys = r.keys;
      status = r.status;
      upstream_status = r.upstream_status;
      error = r.error;
      duration_ms =
        max 0 (int_of_float (Ptime.Span.to_float_s elapsed *. 1000.));
      request_bytes = r.request_bytes;
      response_bytes = r.response_bytes;
      agent_token_id =
        (match s.via with
        | Agent_token { id; _ } -> Some id
        | Session _ -> None);
      agent_token_name =
        (match s.via with
        | Agent_token { name; _ } -> Some name
        | Session _ -> None);
    }
  in
  let+ res = Store.insert_log cfg.store entry in
  match res with
  | Ok () -> ()
  | Error e -> Log.warn (fun m -> m "request log: %s" (Store.error_message e))

(* Upstream connections *)

exception Upstream of Error.t * string

type upstream = { conn : conn; close : unit -> unit Lwt.t }

(* What the responses before a body may have, informational ones included:
   their status lines and headers. *)
let max_response_head = 64 * 1024
let upstream_conn (ic, oc) ~close = { conn = conn_of (ic, oc); close }

(* The name that the upstream's certificate is checked against. x509 checks
   no name when there is none, so a target that is neither an IP address nor
   a host name (an all-numeric last label, say) is refused before connecting:
   otherwise any certificate from a trusted CA would pass. *)
let peer_name ~literal host =
  match literal with
  | Some _ -> Ok None
  | None -> (
      match Result.bind (Domain_name.of_string host) Domain_name.host with
      | Ok d -> Ok (Some d)
      | Error _ -> Error (host ^ " is not a host name that TLS can verify"))

let connect_upstream cfg ~scheme (target : Target.t) =
  let literal = Result.to_option (Ipaddr.of_string target.host) in
  let* host =
    match scheme with
    | `Http -> Lwt.return_none
    | `Https -> (
        match peer_name ~literal target.host with
        | Ok host -> Lwt.return host
        | Error m -> Lwt.fail (Upstream (Error.Upstream_error, m)))
  in
  let* addrs =
    match literal with
    | Some ip -> Lwt.return [ ip ]
    | None -> cfg.resolve target.host
  in
  let allowed = List.filter (Address.allowed ~allow:cfg.allow_private) addrs in
  match (addrs, allowed) with
  | [], _ ->
      Lwt.fail
        (Upstream (Error.Upstream_error, "cannot resolve " ^ target.host))
  | _, [] ->
      Lwt.fail
        (Upstream
           ( Error.Forbidden_address,
             Printf.sprintf "%s resolves to an address that is not allowed"
               target.host ))
  | _, ip :: _ ->
      let domain =
        match ip with
        | Ipaddr.V4 _ -> Unix.PF_INET
        | Ipaddr.V6 _ -> Unix.PF_INET6
      in
      let fd = Lwt_unix.socket domain Unix.SOCK_STREAM 0 in
      let close_fd () = ignore_errors (fun () -> Lwt_unix.close fd) in
      Lwt.catch
        (fun () ->
          let* () =
            Lwt_unix.with_timeout connect_timeout (fun () ->
                Lwt_unix.connect fd
                  (Unix.ADDR_INET (Ipaddr_unix.to_inet_addr ip, target.port)))
          in
          match scheme with
          | `Http ->
              let ic = Lwt_io.of_fd ~mode:Lwt_io.Input fd
              and oc = Lwt_io.of_fd ~mode:Lwt_io.Output fd in
              Lwt.return (upstream_conn (ic, oc) ~close:close_fd)
          | `Https -> (
              match
                Client_tls.config ~authenticator:cfg.upstream_authenticator
                  ?peer_name:host ?ip:literal ~alpn_protocols:[ "http/1.1" ] ()
              with
              | Error (`Msg m) -> Lwt.fail (Upstream (Error.Upstream_error, m))
              | Ok config ->
                  let* t =
                    Lwt_unix.with_timeout connect_timeout (fun () ->
                        Client_tls.handshake config ?host ?ip:literal fd)
                  in
                  let ic, oc = Tls_lwt.of_t t in
                  let close () =
                    let* () = ignore_errors (fun () -> Lwt_io.close oc) in
                    close_fd ()
                  in
                  Lwt.return (upstream_conn (ic, oc) ~close)))
        (fun e ->
          let* () = close_fd () in
          match (e, Client_tls.failure e) with
          | Upstream _, _ -> Lwt.fail e
          | _, Some m ->
              Lwt.fail
                (Upstream
                   ( Error.Upstream_error,
                     Printf.sprintf "TLS with %s failed: %s" target.host m ))
          | _, None ->
              Lwt.fail
                (Upstream
                   ( Error.Upstream_error,
                     Printf.sprintf "cannot connect to %s: %s" target.host
                       (Printexc.to_string e) )))

(* Bodies *)

(* What one read of a body may take from a connection: a chunk's size line,
   at most 32 KiB of its data and the line break after it (or the trailer
   after the last chunk), and what the buffers read ahead (16 KiB in cohttp's,
   4 KiB in the counter's). A line that does not end within it is cut. *)
let max_body_read = 128 * 1024

exception Line_too_long of [ `Agent | `Upstream ]

(* The connection ended before the message did. *)
exception Ended_early of [ `Agent | `Upstream ]

(* [read], counted on [conn]: fails with [Line_too_long side] past
   {!max_body_read}, and with [Ended_early side] when the connection breaks, or
   ends first, unless its end is the end of the body ([whole] is false). *)
let bounded ?(whole = true) side conn read () =
  conn.count.read <- 0;
  conn.count.limit <- max_body_read;
  conn.count.whole <- whole;
  Lwt.finalize
    (fun () ->
      Lwt.catch read (fun e ->
          Log.debug (fun m -> m "body: %s" (Printexc.to_string e));
          Lwt.fail
            (if conn.count.read > conn.count.limit then Line_too_long side
             else Ended_early side)))
    (fun () ->
      conn.count.limit <- max_int;
      conn.count.whole <- false;
      Lwt.return_unit)

let line_too_long_message = function
  | `Agent -> "a line of the request body is too long"
  | `Upstream -> "a line of the response body from upstream is too long"

let ended_early_message = function
  | `Agent -> "the request body ended early"
  | `Upstream -> "the response body from upstream ended early"

let writing_failed_message e =
  "writing to the agent failed: " ^ Printexc.to_string e

let rec copy_body read write count =
  let* chunk = read () in
  match chunk with
  | Cohttp.Transfer.Chunk s ->
      count := !count + String.length s;
      let* () = write s in
      copy_body read write count
  | Cohttp.Transfer.Final_chunk s ->
      count := !count + String.length s;
      write s
  | Cohttp.Transfer.Done -> Lwt.return_unit

let read_whole read ~limit =
  let buf = Buffer.create 4096 in
  let rec go () =
    let* chunk = read () in
    match chunk with
    | Cohttp.Transfer.Chunk s | Cohttp.Transfer.Final_chunk s ->
        Buffer.add_string buf s;
        if Buffer.length buf > limit then Lwt.return_none
        else if match chunk with Final_chunk _ -> true | _ -> false then
          Lwt.return_some (Buffer.contents buf)
        else go ()
    | Cohttp.Transfer.Done -> Lwt.return_some (Buffer.contents buf)
  in
  go ()

let relay a b =
  let rec pump src dst =
    let* s = Ic.read src 16384 in
    if s = "" then Lwt.return_unit
    else
      let* () = Lwt_io.write dst s in
      let* () = Lwt_io.flush dst in
      pump src dst
  in
  Lwt.pick [ pump a.ic b.oc; pump b.ic a.oc ]

(* Whether a request has a body, from its headers only (RFC 9112, section
   6.3): without Transfer-Encoding or Content-Length, a request has no body,
   whatever its method. A length that cohttp would read differently from the
   upstream is refused. *)
let request_body headers =
  if Header.mem headers "transfer-encoding" then
    match Header.get_transfer_encoding headers with
    | Cohttp.Transfer.Chunked -> Ok true
    | _ -> Error "unsupported Transfer-Encoding"
  else
    match Header.get_multi headers "content-length" with
    | [] -> Ok false
    | [ v ] when v <> "" && String.for_all (fun c -> c >= '0' && c <= '9') v
      -> (
        match int_of_string_opt v with
        | Some n -> Ok (n > 0)
        | None -> Error "invalid Content-Length")
    | _ -> Error "invalid Content-Length"

let expects_continue headers =
  match Header.get headers "expect" with
  | Some v -> String.lowercase_ascii (String.trim v) = "100-continue"
  | None -> false

let no_response_body ~meth status =
  meth = `HEAD
  || (status >= 100 && status < 200)
  || status = 204 || status = 304

(* One request: steps 5.1 to 5.5 of "Proxy flow" *)

let rec forward cfg session ~client ~scheme ~(target : Target.t)
    (req : Http.Request.t) ~path ~query =
  let started = cfg.now () in
  let vault = session.vault in
  let meth = Cohttp.Code.string_of_method req.meth in
  let scheme_name = match scheme with `Http -> "http" | `Https -> "https" in
  (* Control characters in the method and the path, which are refused below,
     are logged as %XX. *)
  let log =
    write_log cfg session ~started
      ~meth:(Request_syntax.escape meth)
      ~scheme:scheme_name ~target
      ~path:(Request_syntax.escape path)
  in
  let refuse ?service_name ?(keys = []) ?(request_bytes = 0) ?proposals_url
      ~decision err message =
    let* () =
      ignore_errors (fun () ->
          send_error ?proposals_url client err ~message ~host:(Some target.host)
            ~vault:(Some vault.name))
    in
    let* () =
      log
        {
          (result_log ~decision ~status:(Error.status err)) with
          service_name;
          keys;
          error = Some message;
          request_bytes;
        }
    in
    Lwt.return `Close
  in
  (* The method, the target and the headers are written upstream as they
     came, so they must not hold control characters: an upstream may read a
     bare LF as the end of a line. *)
  let checked =
    Result.bind
      (Request_syntax.check ~meth
         ~target:(path ^ match query with None -> "" | Some q -> "?" ^ q)
         ~headers:(Header.to_list req.headers))
      (fun () -> request_body req.headers)
  in
  let* services = services cfg ~vault_id:vault.id in
  match (checked, services) with
  | Error m, _ -> refuse ~decision:"denied" Error.Bad_request m
  | _, Error m -> refuse ~decision:"error" Error.Internal_error m
  | Ok has_body, Ok services -> (
      let request =
        {
          Service.scheme =
            (match scheme with `Http -> Service.Http | `Https -> Https);
          host = target.host;
          port = target.port;
          path = Path.normalize path;
        }
      in
      match Decision.decide vault.policy services request with
      | Decision.Host_not_allowed ->
          refuse ~decision:"denied" Error.Host_not_allowed
            ?proposals_url:(proposals_url cfg session)
            (Printf.sprintf "no service of vault %s matches %s" vault.name
               target.host)
      | Decision.Service_disabled s ->
          refuse ~service_name:s.name ~decision:"denied" Error.Service_disabled
            (Printf.sprintf "service %s is disabled" s.name)
      | Decision.Ambiguous _ ->
          refuse ~decision:"denied" Error.Ambiguous_service
            "several services match equally"
      | Decision.Invalid_path m ->
          refuse ~decision:"denied" Error.Bad_request ("invalid path: " ^ m)
      | (Decision.Forward_unmatched | Decision.Use _) as outcome -> (
          let service =
            match outcome with Decision.Use s -> Some s | _ -> None
          in
          let service_name =
            Option.map (fun (s : Service.t) -> s.name) service
          in
          let keys =
            match service with Some s -> Service.keys s | None -> []
          in
          let* values = load_values cfg ~vault_id:vault.id keys in
          match values with
          | Error (err, m) -> refuse ?service_name ~keys ~decision:"error" err m
          | Ok values -> (
              let value k =
                Option.value ~default:"" (List.assoc_opt k values)
              in
              let headers =
                Header.to_list req.headers |> Rewrite.strip_hop_by_hop
              in
              let headers =
                match scheme with
                | `Http ->
                    Rewrite.remove headers "host"
                    @ [ ("host", Target.host_header target ~default_port:80) ]
                | `Https ->
                    (* The Host must be the host of CONNECT, which the
                       services were matched against. *)
                    Rewrite.remove headers "host"
                    @ [ ("host", Target.host_header target ~default_port:443) ]
              in
              (* keystile answers Expect itself below; the upstream must not
                 send 100 Continue for a body that is already on its way. *)
              let headers = Rewrite.remove headers "expect" in
              let r = { Rewrite.path; query; headers } in
              let rewritten =
                match service with
                | Some s -> Rewrite.apply s value r
                | None -> Ok r
              in
              match rewritten with
              | Error (Rewrite.Not_allowed m) ->
                  refuse ?service_name ~decision:"denied"
                    Error.Placeholder_not_allowed m
              | Error (Rewrite.Bad_value m) ->
                  refuse ?service_name ~decision:"error" Error.Credential_error
                    m
              | Ok r -> (
                  let reader = Req.make_body_reader req client.ic in
                  let read =
                    bounded `Agent client (fun () -> Req.read_body_chunk reader)
                  in
                  let* () =
                    if has_body && expects_continue req.headers then
                      let* () =
                        Lwt_io.write client.oc "HTTP/1.1 100 Continue\r\n\r\n"
                      in
                      Lwt_io.flush client.oc
                    else Lwt.return_unit
                  in
                  let* body =
                    match service with
                    | Some s when has_body && Rewrite.body_substitutions s ->
                        Lwt.catch
                          (fun () ->
                            let+ b = read_whole read ~limit:cfg.max_body in
                            match b with
                            | None -> `Too_large
                            | Some b ->
                                `String (Rewrite.apply_body s value r.headers b))
                          (function
                            | Line_too_long side -> Lwt.return (`Too_long side)
                            | Ended_early side -> Lwt.return (`Ended side)
                            | e -> Lwt.fail e)
                    | _ -> Lwt.return (if has_body then `Stream else `Empty)
                  in
                  match body with
                  | `Too_long side ->
                      refuse ?service_name ~decision:"denied" Error.Bad_request
                        (line_too_long_message side)
                  | `Ended side ->
                      refuse ?service_name ~decision:"denied" Error.Bad_request
                        (ended_early_message side)
                  | `Too_large ->
                      refuse ?service_name ~decision:"denied"
                        Error.Body_too_large
                        (Printf.sprintf "the body is larger than %d bytes"
                           cfg.max_body)
                  | (`String _ | `Stream | `Empty) as body ->
                      let headers =
                        match body with
                        | `String b ->
                            Rewrite.remove
                              (Rewrite.remove r.headers "content-length")
                              "transfer-encoding"
                            @ [
                                ( "content-length",
                                  string_of_int (String.length b) );
                              ]
                        | `Stream -> (
                            match Header.get_transfer_encoding req.headers with
                            | Cohttp.Transfer.Chunked ->
                                Rewrite.remove r.headers "content-length"
                                @ [ ("transfer-encoding", "chunked") ]
                            | _ -> r.headers)
                        | `Empty -> r.headers
                      in
                      let resource =
                        r.path
                        ^ match r.query with None -> "" | Some q -> "?" ^ q
                      in
                      let upstream_req : Http.Request.t =
                        {
                          headers = Header.of_list headers;
                          meth = req.meth;
                          resource;
                          version = `HTTP_1_1;
                        }
                      in
                      let decision =
                        match service with
                        | Some _ -> "injected"
                        | None -> "passthrough"
                      in
                      (* What may have reached the upstream: the credentials,
                         and how much of the body. *)
                      let sent = ref [] and request_bytes = ref 0 in
                      let refuse_sent ~decision err message =
                        refuse ?service_name ~keys:!sent
                          ~request_bytes:!request_bytes ~decision err message
                      in
                      Lwt.catch
                        (fun () ->
                          let* up = connect_upstream cfg ~scheme target in
                          sent := keys;
                          Lwt.finalize
                            (fun () ->
                              exchange cfg ~client ~up ~req ~upstream_req ~body
                                ~read ~log ~decision ~service_name ~keys
                                ~request_bytes)
                            up.close)
                        (function
                          | Line_too_long `Agent ->
                              refuse_sent ~decision:"error" Error.Bad_request
                                (line_too_long_message `Agent)
                          | Ended_early `Agent ->
                              refuse_sent ~decision:"error" Error.Bad_request
                                (ended_early_message `Agent)
                          | Upstream (err, m) ->
                              refuse_sent
                                ~decision:
                                  (if err = Error.Forbidden_address then
                                     "denied"
                                   else "error")
                                err m
                          | e ->
                              (* Before the response started: {!exchange}
                                 does not fail after that. *)
                              refuse_sent ~decision:"error" Error.Upstream_error
                                (Printexc.to_string e))))))

(* Fails only while nothing of a response has been written to [client].
   [request_bytes] counts the body as it goes upstream. *)
and exchange cfg ~client ~up ~req ~upstream_req ~body ~read ~log ~decision
    ~service_name ~keys ~request_bytes =
  let* () =
    Req.write ~flush:false
      (fun writer ->
        match body with
        | `Empty -> Lwt.return_unit
        | `String b ->
            request_bytes := String.length b;
            Req.write_body writer b
        | `Stream -> copy_body read (Req.write_body writer) request_bytes)
      upstream_req up.conn.oc
  in
  let* () = Lwt_io.flush up.conn.oc in
  (* Informational responses (100, 103) come before the final one; they are
     not forwarded. 101 is final: the connection is relayed from then on. *)
  let rec read_final () =
    let* resp = Resp.read up.conn.ic in
    match resp with
    | `Ok r
      when let c = Cohttp.Code.code_of_status r.status in
           c >= 100 && c < 200 && c <> 101 ->
        read_final ()
    | resp -> Lwt.return resp
  in
  (* The timeout covers all informational responses too, so an upstream
     cannot hold the connection by sending 1xx forever. *)
  up.conn.count.read <- 0;
  up.conn.count.limit <- max_response_head;
  up.conn.count.whole <- true;
  let* resp =
    Lwt.finalize
      (fun () ->
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout cfg.limits.response_timeout read_final)
          (function
            | Lwt_unix.Timeout ->
                Lwt.fail
                  (Upstream
                     ( Error.Upstream_timeout,
                       Printf.sprintf "no response from upstream within %g s"
                         cfg.limits.response_timeout ))
            | _ when up.conn.count.read > up.conn.count.limit ->
                Lwt.fail
                  (Upstream
                     ( Error.Upstream_error,
                       Printf.sprintf
                         "the response head from upstream is larger than %d KiB"
                         (max_response_head / 1024) ))
            | End_of_file -> Lwt.return `Eof
            | e -> Lwt.fail e))
      (fun () ->
        (* The body is streamed, each read limited by {!bounded}. *)
        up.conn.count.limit <- max_int;
        up.conn.count.whole <- false;
        Lwt.return_unit)
  in
  match resp with
  | `Eof | `Invalid _ ->
      let message =
        match resp with
        | `Invalid m -> "invalid response from upstream: " ^ m
        | _ -> "upstream closed the connection"
      in
      Lwt.fail (Upstream (Error.Upstream_error, message))
  | `Ok resp ->
      let status = Cohttp.Code.code_of_status resp.status in
      let headers = Header.to_list resp.headers |> Rewrite.strip_hop_by_hop in
      let finish ?error ~response_bytes ~keep () =
        let* () =
          log
            {
              decision;
              service_name;
              keys;
              status;
              upstream_status = Some status;
              error;
              request_bytes = !request_bytes;
              response_bytes;
            }
        in
        Lwt.return (if keep then `Keep else `Close)
      in
      if status = 101 then
        let* error =
          Lwt.catch
            (fun () ->
              let* () =
                Resp.write_header
                  { resp with headers = Header.of_list headers }
                  client.oc
              in
              let+ () = Lwt_io.flush client.oc in
              None)
            (fun e -> Lwt.return (Some (writing_failed_message e)))
        in
        let* outcome = finish ?error ~response_bytes:0 ~keep:false () in
        let+ () =
          if error = None then ignore_errors (fun () -> relay client up.conn)
          else Lwt.return_unit
        in
        outcome
      else
        let no_body = no_response_body ~meth:req.meth status in
        let encoding = Header.get_transfer_encoding resp.headers in
        let keep =
          Http.Request.is_keep_alive req
          && Http.Response.is_keep_alive resp
          && (no_body || encoding <> Cohttp.Transfer.Unknown)
        in
        let headers =
          (match encoding with
            | Cohttp.Transfer.Chunked when not no_body ->
                Rewrite.remove headers "content-length"
                @ [ ("transfer-encoding", "chunked") ]
            | _ -> headers)
          @ if keep then [] else [ ("connection", "close") ]
        in
        let out = { resp with headers = Header.of_list headers } in
        let response_bytes = ref 0 in
        (* Without a length, the end of the connection is that of the body. *)
        let whole = encoding <> Cohttp.Transfer.Unknown in
        let* error =
          Lwt.catch
            (fun () ->
              let* () =
                if no_body then Resp.write_header out client.oc
                else
                  let reader = Resp.make_body_reader resp up.conn.ic in
                  Resp.write ~flush:false
                    (fun writer ->
                      copy_body
                        (bounded ~whole `Upstream up.conn (fun () ->
                             Resp.read_body_chunk reader))
                        (Resp.write_body writer) response_bytes)
                    out client.oc
              in
              let+ () = Lwt_io.flush client.oc in
              None)
            (fun e ->
              (* Part of the response is out. Whatever keystile wrote now would
                 be read as the rest of it, so it only closes the connection:
                 the agent sees that the body is not whole. *)
              let+ () = ignore_errors (fun () -> Lwt_io.flush client.oc) in
              Some
                (match e with
                | Line_too_long side -> line_too_long_message side
                | Ended_early side -> ended_early_message side
                | e -> writing_failed_message e))
        in
        finish ?error ~response_bytes:!response_bytes
          ~keep:(keep && error = None)
          ()

(* Inside a tunnel: requests in origin form, for the host of CONNECT *)

let read_request ?(timeout = fun cfg -> cfg.limits.header_timeout) cfg client =
  Lwt_unix.with_timeout (timeout cfg) (fun () -> Req.read client.ic)

let rec tunnel cfg session client target =
  let* r = read_request cfg client in
  match r with
  | `Eof -> Lwt.return_unit
  | `Invalid m ->
      send_error client Error.Bad_request ~message:m
        ~host:(Some target.Target.host) ~vault:None
  | `Ok req -> (
      let* s = recheck cfg session in
      match s with
      | None ->
          send_proxy_auth_required client
            "the session or agent token is no longer valid"
      | Some session -> (
          if String.length req.resource = 0 || req.resource.[0] <> '/' then
            send_error client Error.Bad_request
              ~message:"requests in a tunnel must be in origin form"
              ~host:(Some target.host) ~vault:None
          else
            let path, query = Target.split_resource req.resource in
            let* next =
              forward cfg session ~client ~scheme:`Https ~target req ~path
                ~query
            in
            match next with
            | `Keep -> tunnel cfg session client target
            | `Close -> Lwt.return_unit))

let buffered conn =
  Ic.with_input_buffer conn.ic ~f:(fun _ ~pos:_ ~len -> (len, 0))

let connect cfg session ~raw ~client (req : Http.Request.t) =
  match Target.of_authority req.resource with
  | Error m ->
      send_error client Error.Bad_request ~message:m ~host:None ~vault:None
  | Ok target -> (
      let vault = session.vault in
      let started = cfg.now () in
      let* services = services cfg ~vault_id:vault.id in
      match services with
      | Error m ->
          send_error client Error.Internal_error ~message:m
            ~host:(Some target.host) ~vault:(Some vault.name)
      | Ok services -> (
          if
            not
              (Decision.connect_allowed vault.policy services ~host:target.host
                 ~port:target.port)
          then
            let message =
              Printf.sprintf "no service of vault %s matches %s" vault.name
                target.host
            in
            let* () =
              send_error client Error.Host_not_allowed ~message
                ?proposals_url:(proposals_url cfg session)
                ~host:(Some target.host) ~vault:(Some vault.name)
            in
            write_log cfg session ~started ~meth:"CONNECT" ~scheme:"https"
              ~target ~path:""
              {
                (result_log ~decision:"denied" ~status:403) with
                error = Some message;
              }
          else if buffered client > 0 then
            send_error client Error.Bad_request
              ~message:"data was sent before the tunnel was established"
              ~host:(Some target.host) ~vault:None
          else
            let tls_config =
              match Ca.leaf cfg.ca ~now:(cfg.now ()) target.host with
              | Error m -> Error m
              | Ok (cert, key) -> (
                  match
                    Tls.Config.server
                      ~certificates:(`Single ([ cert ], key))
                      ~alpn_protocols:[ "http/1.1" ] ()
                  with
                  | Ok c -> Ok c
                  | Error (`Msg m) -> Error m)
            in
            match tls_config with
            | Error m ->
                send_error client Error.Internal_error ~message:m
                  ~host:(Some target.host) ~vault:(Some vault.name)
            | Ok tls_config ->
                let* () =
                  Lwt_io.write client.oc
                    "HTTP/1.1 200 Connection established\r\n\r\n"
                in
                let* () = Lwt_io.flush client.oc in
                let* t =
                  Lwt_unix.with_timeout cfg.limits.header_timeout (fun () ->
                      Tls_lwt.Unix.server_of_channels tls_config raw)
                in
                let ic, oc = Tls_lwt.of_t t in
                let inner = conn_of (ic, oc) in
                Lwt.finalize
                  (fun () -> tunnel cfg session inner target)
                  (fun () -> ignore_errors (fun () -> Lwt_io.close oc))))

(* The connection from the agent *)

(* Open connections per agent, by agent id (not name: an agent can be renamed).
   All sessions of an agent share its places. A connection counts for the agent
   of its first authenticated request. *)
let per_agent : (string, int) Hashtbl.t = Hashtbl.create 16

let release_agent id =
  match Hashtbl.find_opt per_agent id with
  | Some n when n > 1 -> Hashtbl.replace per_agent id (n - 1)
  | _ -> Hashtbl.remove per_agent id

let send_too_many_connections conn (session : session) =
  send_error conn Error.Too_many_connections
    ~message:
      (Printf.sprintf "agent %s has too many connections open"
         session.agent_name)
    ~host:None ~vault:(Some session.vault.name)

(* [held] is the agent that this connection counts for, once there is one. *)
let rec plain cfg ~raw ~client ~held =
  let* r =
    match !held with
    | None ->
        (* Before the agent has shown a token: a shorter wait. *)
        read_request ~timeout:(fun cfg -> cfg.limits.auth_timeout) cfg client
    | Some _ -> read_request cfg client
  in
  match r with
  | `Eof -> Lwt.return_unit
  | `Invalid m ->
      send_error client Error.Bad_request ~message:m ~host:None ~vault:None
  | `Ok req -> (
      let* session = authenticate cfg req.headers in
      match session with
      | None ->
          send_proxy_auth_required client
            "a valid session or agent token is required"
      | Some session ->
          let id = session.agent_id in
          let over =
            !held = None
            && Option.value ~default:0 (Hashtbl.find_opt per_agent id)
               >= cfg.limits.max_connections_per_agent
          in
          if over then send_too_many_connections client session
          else (
            if !held = None then (
              held := Some id;
              Hashtbl.replace per_agent id
                (1 + Option.value ~default:0 (Hashtbl.find_opt per_agent id)));
            if req.meth = `CONNECT then connect cfg session ~raw ~client req
            else
              match Target.of_absolute req.resource with
              | Error m ->
                  send_error client Error.Bad_request ~message:m ~host:None
                    ~vault:None
              | Ok { scheme = `Https; target; _ } ->
                  send_error client Error.Bad_request
                    ~message:"use CONNECT for https" ~host:(Some target.host)
                    ~vault:None
              | Ok { target; path; query; scheme = `Http } -> (
                  let* next =
                    forward cfg session ~client ~scheme:`Http ~target req ~path
                      ~query
                  in
                  match next with
                  | `Keep -> plain cfg ~raw ~client ~held
                  | `Close -> Lwt.return_unit)))

let handle cfg fd =
  let ic = Lwt_io.of_fd ~mode:Lwt_io.Input ~close:Lwt.return fd
  and oc = Lwt_io.of_fd ~mode:Lwt_io.Output ~close:Lwt.return fd in
  let client = conn_of (ic, oc) in
  let held = ref None in
  Lwt.finalize
    (fun () ->
      Lwt.catch
        (fun () -> plain cfg ~raw:(ic, oc) ~client ~held)
        (fun e ->
          Log.debug (fun m -> m "connection: %s" (Printexc.to_string e));
          Lwt.return_unit))
    (fun () ->
      Option.iter release_agent !held;
      ignore_errors (fun () -> Lwt_unix.close fd))

let listen = Listener.listen

let accept_loop cfg fd =
  Listener.accept_loop ~name:"proxy" ~max_connections:cfg.limits.max_connections
    fd (fun client _ -> handle cfg client)
