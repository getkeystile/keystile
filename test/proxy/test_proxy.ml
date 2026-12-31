open Keystile_core
open Keystile_proxy
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto
module Ca = Keystile_ca.Ca
module Ic = Cohttp_lwt_unix.Private.Input_channel
module Req = Cohttp_lwt_unix.Request
module Resp = Cohttp_lwt_unix.Response
open Lwt.Syntax

let get = function Ok x -> x | Error e -> Alcotest.fail e

let ok what p =
  let+ r = p in
  match r with
  | Ok x -> x
  | Error e -> Alcotest.failf "%s: %s" what (Store.error_message e)

(* Pure parts *)

let auth_tests =
  let check name input expected =
    Alcotest_lwt.test_case_sync name `Quick (fun () ->
        let got =
          Option.map
            (fun (a : Proxy_auth.t) -> (a.token, a.vault))
            (Proxy_auth.parse input)
        in
        Alcotest.(check (option (pair string (option string))))
          name expected got)
  in
  [
    check "basic with vault"
      ("Basic " ^ Base64.encode_string "ks_sess_abc:main")
      (Some ("ks_sess_abc", Some "main"));
    check "basic without vault"
      ("basic " ^ Base64.encode_string "ks_sess_abc")
      (Some ("ks_sess_abc", None));
    check "basic with empty vault"
      ("Basic " ^ Base64.encode_string "ks_sess_abc:")
      (Some ("ks_sess_abc", None));
    check "bearer" "Bearer ks_sess_abc" (Some ("ks_sess_abc", None));
    check "empty token" ("Basic " ^ Base64.encode_string ":main") None;
    check "bad base64" "Basic !!!" None;
    check "other scheme" "Digest x" None;
  ]

let target_tests =
  let authority name input expected =
    Alcotest_lwt.test_case_sync name `Quick (fun () ->
        let got =
          Result.to_option (Target.of_authority input)
          |> Option.map (fun (t : Target.t) -> (t.host, t.port))
        in
        Alcotest.(check (option (pair string int))) name expected got)
  in
  [
    authority "host and port" "API.Example.com:443"
      (Some ("api.example.com", 443));
    authority "ipv6" "[::1]:8443" (Some ("::1", 8443));
    authority "no port" "api.example.com" None;
    authority "bad port" "api.example.com:99999" None;
    authority "signed port" "api.example.com:+80" None;
    Alcotest_lwt.test_case_sync "absolute form" `Quick (fun () ->
        let a = get (Target.of_absolute "http://Api.Example.com/v1/x?q=1#f") in
        Alcotest.(check string) "host" "api.example.com" a.target.host;
        Alcotest.(check int) "port" 80 a.target.port;
        Alcotest.(check string) "path" "/v1/x" a.path;
        Alcotest.(check (option string)) "query" (Some "q=1") a.query;
        let a = get (Target.of_absolute "http://h.example:8080?x") in
        Alcotest.(check int) "port" 8080 a.target.port;
        Alcotest.(check string) "path" "/" a.path;
        Alcotest.(check (option string)) "query" (Some "x") a.query;
        Alcotest.(check bool)
          "userinfo" true
          (Result.is_error (Target.of_absolute "http://u:p@h.example/"));
        Alcotest.(check bool)
          "relative" true
          (Result.is_error (Target.of_absolute "/x")));
  ]

let address_tests =
  let check name addr expected =
    Alcotest_lwt.test_case_sync name `Quick (fun () ->
        Alcotest.(check bool)
          name expected
          (Address.forbidden (Ipaddr.of_string_exn addr)))
  in
  [
    check "loopback" "127.0.0.1" true;
    check "private" "10.1.2.3" true;
    check "private 172" "172.20.0.1" true;
    check "metadata" "169.254.169.254" true;
    check "shared" "100.64.0.1" true;
    check "unspecified" "0.0.0.0" true;
    check "public" "93.184.216.34" false;
    check "ipv6 loopback" "::1" true;
    check "ipv6 unique local" "fd00:ec2::254" true;
    check "ipv6 link-local" "fe80::1" true;
    check "mapped loopback" "::ffff:127.0.0.1" true;
    check "mapped public" "::ffff:93.184.216.34" false;
    check "ipv6 public" "2606:4700:4700::1111" false;
  ]

let allowed_tests =
  let allow =
    List.map
      (fun s -> Result.get_ok (Address.prefix_of_string s))
      [ "10.1.0.0/16"; "192.168.1.5"; "fd00:1::/32" ]
  in
  let check name addr expected =
    Alcotest_lwt.test_case_sync name `Quick (fun () ->
        Alcotest.(check bool)
          name expected
          (Address.allowed ~allow (Ipaddr.of_string_exn addr)))
  in
  [
    check "public" "93.184.216.34" true;
    check "in a block" "10.1.200.3" true;
    check "outside the block" "10.2.0.1" false;
    check "the one address" "192.168.1.5" true;
    check "next to it" "192.168.1.6" false;
    check "loopback not listed" "127.0.0.1" false;
    check "metadata not listed" "169.254.169.254" false;
    check "ipv6 in a block" "fd00:1::5" true;
    check "ipv6 outside" "fd00:2::5" false;
    check "mapped in a block" "::ffff:10.1.0.9" true;
    check "mapped outside" "::ffff:10.2.0.9" false;
    Alcotest_lwt.test_case_sync "each family only by its own blocks" `Quick
      (fun () ->
        let allowed allow addr =
          Address.allowed
            ~allow:(List.map Ipaddr.Prefix.of_string_exn allow)
            (Ipaddr.of_string_exn addr)
        in
        List.iter
          (fun addr ->
            Alcotest.(check bool)
              ("::/0 and " ^ addr) false (allowed [ "::/0" ] addr))
          [ "169.254.169.254"; "127.0.0.1"; "10.0.0.1"; "::ffff:127.0.0.1" ];
        Alcotest.(check bool)
          "0.0.0.0/0 and ::1" false
          (allowed [ "0.0.0.0/0" ] "::1");
        List.iter
          (fun addr ->
            Alcotest.(check bool)
              ("both and " ^ addr) true
              (allowed [ "0.0.0.0/0"; "::/0" ] addr))
          [ "10.0.0.1"; "fd00::1"; "::ffff:169.254.169.254" ]);
    Alcotest_lwt.test_case_sync "nothing allowed" `Quick (fun () ->
        Alcotest.(check bool)
          "private" false
          (Address.allowed ~allow:[] (Ipaddr.of_string_exn "10.1.0.1")));
    Alcotest_lwt.test_case_sync "parsing" `Quick (fun () ->
        let parse s =
          Result.map Ipaddr.Prefix.to_string (Address.prefix_of_string s)
        in
        Alcotest.(check (result string string))
          "host bits" (Ok "10.1.0.0/16") (parse "10.1.2.3/16");
        Alcotest.(check (result string string))
          "one address" (Ok "10.1.2.3/32") (parse "10.1.2.3");
        Alcotest.(check (result string string))
          "ipv6" (Ok "::1/128") (parse "::1");
        Alcotest.(check bool) "a name" true (Result.is_error (parse "db.local"));
        Alcotest.(check bool)
          "a mapped block" true
          (Result.is_error (parse "::ffff:10.0.0.0/104"));
        Alcotest.(check bool)
          "a mapped address" true
          (Result.is_error (parse "::ffff:10.0.0.1"));
        Alcotest.(check bool)
          "a bad length" true
          (Result.is_error (parse "10.0.0.0/33")));
  ]

let bearer_service ?(substitutions = []) ?(substitution_headers = [])
    ?(substitution_query_params = []) ?(enabled = true) ?port ~host name =
  get
    (Service.make ~name ~host ?port
       ~auth:(Auth.Bearer { token = "TOKEN" })
       ~substitutions ~substitution_headers ~substitution_query_params ~enabled
       ())

let sub ?(surfaces = [ Substitution.Query; Header ]) () =
  get (Substitution.make ~key:"KEY" ~placeholder:"__KEY__" ~surfaces ())

let rewrite_tests =
  [
    Alcotest_lwt.test_case_sync "hop-by-hop headers" `Quick (fun () ->
        let h =
          Rewrite.strip_hop_by_hop
            [
              ("Host", "a.example");
              ("Proxy-Authorization", "Basic x");
              ("Connection", "keep-alive, X-Secret");
              ("X-Secret", "1");
              ("Keep-Alive", "timeout=5");
              ("Transfer-Encoding", "chunked");
              ("Accept", "*/*");
            ]
        in
        Alcotest.(check (list (pair string string)))
          "kept"
          [ ("Host", "a.example"); ("Accept", "*/*") ]
          h);
    Alcotest_lwt.test_case_sync "upgrade is kept" `Quick (fun () ->
        let h =
          Rewrite.strip_hop_by_hop
            [ ("Connection", "Upgrade"); ("Upgrade", "websocket") ]
        in
        Alcotest.(check (list (pair string string)))
          "kept"
          [ ("Connection", "Upgrade"); ("Upgrade", "websocket") ]
          h);
    Alcotest_lwt.test_case_sync "auth and substitutions" `Quick (fun () ->
        let s =
          bearer_service ~host:"api.example.com"
            ~substitutions:[ sub () ]
            ~substitution_headers:[ "x-key" ] ~substitution_query_params:[ "k" ]
            "api"
        in
        let value = function "TOKEN" -> "t0k" | "KEY" -> "a b" | _ -> "" in
        let r =
          get
            (Result.map_error
               (function Rewrite.Not_allowed m | Bad_value m -> m)
               (Rewrite.apply s value
                  {
                    path = "/v1/x";
                    query = Some "a=1&k=__KEY__";
                    headers =
                      [ ("authorization", "Bearer fake"); ("X-Key", "__KEY__") ];
                  }))
        in
        Alcotest.(check string) "path" "/v1/x" r.path;
        Alcotest.(check (option string)) "query" (Some "a=1&k=a%20b") r.query;
        Alcotest.(check (list (pair string string)))
          "headers"
          [ ("X-Key", "a b"); ("Authorization", "Bearer t0k") ]
          r.headers);
    Alcotest_lwt.test_case_sync "placeholders where they are not replaced"
      `Quick (fun () ->
        let s =
          bearer_service ~host:"api.example.com"
            ~substitutions:[ sub () ]
            ~substitution_headers:[ "X-Key" ] ~substitution_query_params:[ "k" ]
            "api"
        in
        let refused name r =
          Alcotest.(check bool)
            name true
            (match Rewrite.apply s (fun _ -> "v") r with
            | Error (Rewrite.Not_allowed _) -> true
            | _ -> false)
        in
        let r = { Rewrite.path = "/"; query = None; headers = [] } in
        refused "path" { r with path = "/echo/__KEY__" };
        refused "other header" { r with headers = [ ("X-Debug", "__KEY__") ] };
        refused "other parameter" { r with query = Some "k=1&echo=__KEY__" };
        refused "after a semicolon" { r with query = Some "k=1;echo=__KEY__" };
        refused "in a name" { r with query = Some "__KEY__=1" };
        let only_body =
          bearer_service ~host:"api.example.com"
            ~substitutions:[ sub ~surfaces:[ Body ] () ]
            ~substitution_headers:[ "X-Key" ] "api"
        in
        Alcotest.(check bool)
          "allowed header, but not a header substitution" true
          (Result.is_error
             (Rewrite.apply only_body
                (fun _ -> "v")
                { r with headers = [ ("x-key", "__KEY__") ] }));
        Alcotest.(check bool)
          "no substitutions, nothing to refuse" true
          (Result.is_ok
             (Rewrite.apply
                (bearer_service ~host:"api.example.com" "api")
                (fun _ -> "v")
                { r with path = "/__KEY__" })));
    Alcotest_lwt.test_case_sync "value with a newline" `Quick (fun () ->
        let s = bearer_service ~host:"api.example.com" "api" in
        Alcotest.(check bool)
          "refused" true
          (Result.is_error
             (Rewrite.apply s
                (fun _ -> "a\r\nX: y")
                { path = "/"; query = None; headers = [] })));
    Alcotest_lwt.test_case_sync "error body" `Quick (fun () ->
        let j =
          Yojson.Safe.from_string
            (Error.body Error.Host_not_allowed ~message:"m"
               ~host:(Some "h.example") ~vault:(Some "main"))
        in
        Alcotest.(check string)
          "code" "host_not_allowed"
          Yojson.Safe.Util.(member "error" j |> to_string);
        Alcotest.(check int) "status" 403 (Error.status Error.Host_not_allowed));
  ]

(* End to end: an upstream server, the proxy, and a client *)

let localhost = Ipaddr.V4 Ipaddr.V4.localhost
let now () = Ptime_clock.now ()

(* The upstream echoes what it received as JSON. *)
let echo_response (req : Http.Request.t) body =
  let headers =
    `Assoc
      (List.map
         (fun (k, v) -> (String.lowercase_ascii k, `String v))
         (Cohttp.Header.to_list req.headers))
  in
  Yojson.Safe.to_string
    (`Assoc
       [
         ("method", `String (Cohttp.Code.string_of_method req.meth));
         ("resource", `String req.resource);
         ("headers", headers);
         ("body", `String body);
       ])

let read_body read =
  let buf = Buffer.create 256 in
  let rec go () =
    let* c = read () in
    match c with
    | Cohttp.Transfer.Chunk s ->
        Buffer.add_string buf s;
        go ()
    | Cohttp.Transfer.Final_chunk s ->
        Buffer.add_string buf s;
        Lwt.return (Buffer.contents buf)
    | Cohttp.Transfer.Done -> Lwt.return (Buffer.contents buf)
  in
  go ()

(* Whether the upstream wrote all of /endless-chunk: the proxy should hang up
   long before. *)
let endless_chunk_written = ref false
let one_chunk = String.make (1024 * 1024) 'b'

let serve_echo ic oc =
  let ic = Ic.create ic in
  let rec loop () =
    let* r = Req.read ic in
    match r with
    | `Eof | `Invalid _ -> Lwt.return_unit
    | `Ok req when String.starts_with ~prefix:"/endless-chunk" req.resource ->
        (* A chunk size line of 8 MiB, without a line break. *)
        let a = String.make (64 * 1024) 'a' in
        let* () =
          Lwt_io.write oc
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
        in
        let rec go i =
          if i = 0 then (
            endless_chunk_written := true;
            Lwt.return_unit)
          else
            let* () = Lwt_io.write oc a in
            let* () = Lwt_io.flush oc in
            go (i - 1)
        in
        go 128
    | `Ok req when String.starts_with ~prefix:"/one-chunk" req.resource ->
        (* One chunk of 1 MiB without a line break in it. *)
        let* () =
          Lwt_io.write oc
            (Printf.sprintf
               "HTTP/1.1 200 OK\r\n\
                Transfer-Encoding: chunked\r\n\
                \r\n\
                %x\r\n\
                %s\r\n\
                0\r\n\
                \r\n"
               (String.length one_chunk) one_chunk)
        in
        let* () = Lwt_io.flush oc in
        loop ()
    | `Ok req ->
        (* Like nginx and Go: ask for the body when the client expects it,
           and send an informational response first on /early. *)
        let* () =
          match Cohttp.Header.get req.headers "expect" with
          | Some e when String.lowercase_ascii e = "100-continue" ->
              Lwt_io.write oc "HTTP/1.1 100 Continue\r\n\r\n"
          | _ -> Lwt.return_unit
        in
        let* () =
          if String.starts_with ~prefix:"/big-head" req.resource then
            (* 48 KiB of headers: under the proxy's limit. *)
            let pad = String.make 1000 'a' in
            Lwt_io.write oc
              ("HTTP/1.1 103 Early Hints\r\n"
              ^ String.concat ""
                  (List.init 48 (fun i ->
                       Printf.sprintf "X-Pad-%d: %s\r\n" i pad))
              ^ "\r\n")
          else Lwt.return_unit
        in
        let* () =
          if String.starts_with ~prefix:"/endless-head" req.resource then
            (* Headers that never end, until the proxy hangs up. *)
            let pad = String.make 1000 'a' in
            let rec go i =
              let* () =
                Lwt_io.write oc (Printf.sprintf "X-Pad-%d: %s\r\n" i pad)
              in
              go (i + 1)
            in
            Lwt.catch
              (fun () ->
                let* () = Lwt_io.write oc "HTTP/1.1 200 OK\r\n" in
                go 0)
              (fun _ -> Lwt.fail Exit)
          else Lwt.return_unit
        in
        let* () =
          if String.starts_with ~prefix:"/early" req.resource then
            Lwt_io.write oc "HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\n"
          else Lwt.return_unit
        in
        let* () = Lwt_io.flush oc in
        (* The length of a request body comes from its headers only. *)
        let has_body =
          match Cohttp.Header.get_transfer_encoding req.headers with
          | Cohttp.Transfer.Chunked -> true
          | Fixed n -> n > 0L
          | Unknown -> false
        in
        let* body =
          if not has_body then Lwt.return ""
          else
            let reader = Req.make_body_reader req ic in
            read_body (fun () -> Req.read_body_chunk reader)
        in
        let out = echo_response req body in
        let* () =
          Lwt_io.write oc
            (Printf.sprintf
               "HTTP/1.1 200 OK\r\n\
                Content-Type: application/json\r\n\
                Content-Length: %d\r\n\
                \r\n\
                %s"
               (String.length out) out)
        in
        let* () = Lwt_io.flush oc in
        loop ()
  in
  loop ()

let port_of fd =
  match Lwt_unix.getsockname fd with
  | Unix.ADDR_INET (_, p) -> p
  | Unix.ADDR_UNIX _ -> assert false

let loopback = Unix.ADDR_INET (Unix.inet_addr_loopback, 0)

let start_upstream ?tls ~connections () =
  let* fd = Proxy.listen loopback in
  let rec loop () =
    let* client, _ = Lwt_unix.accept fd in
    incr connections;
    Lwt.async (fun () ->
        Lwt.catch
          (fun () ->
            let* ic, oc =
              match tls with
              | None ->
                  Lwt.return
                    ( Lwt_io.of_fd ~mode:Lwt_io.Input client,
                      Lwt_io.of_fd ~mode:Lwt_io.Output client )
              | Some config ->
                  let+ t = Tls_lwt.Unix.server_of_fd config client in
                  Tls_lwt.of_t t
            in
            let* () = serve_echo ic oc in
            Lwt_io.close oc)
          (fun _ ->
            Lwt.catch
              (fun () -> Lwt_unix.close client)
              (fun _ -> Lwt.return_unit)));
    loop ()
  in
  Lwt.async loop;
  Lwt.return (port_of fd)

type env = {
  store : Store.t;
  proxy_port : int;
  tls_port : int;
  plain_port : int;
  ca : Ca.t;
  token : string;
  session : Store.session;
  vault : Store.vault;
  maker : string;
      (** The user who makes the sessions, a member of the vault. *)
  dek : Crypto.key;
  upstream_ca : Ca.t;
  cfg : Proxy.config;
  upstream_connections : int ref;
      (** The connections that both upstreams accepted. *)
  listeners : Lwt_unix.file_descr list ref;
      (** Closed after the test, with the proxy's. *)
}

let all_addresses =
  [
    Ipaddr.Prefix.of_string_exn "0.0.0.0/0"; Ipaddr.Prefix.of_string_exn "::/0";
  ]

let with_env ?(allow_private = all_addresses)
    ?(resolve = fun _ -> Lwt.return [ localhost ])
    ?(max_body = Proxy.default_max_body) ?(limits = Proxy.default_limits)
    ?(clock = now) ?upstream f =
  Crypto.init_rng ();
  Test_db.with_store @@ fun store ->
  let dek, _ = Crypto.generate_key () in
  let ca = get (Ca.create ~now:(now ())) in
  (* The upstream's own CA, which the proxy trusts. *)
  let upstream_ca = get (Ca.create ~now:(now ())) in
  (* [upstream] makes the upstream's TLS, with the CA that the proxy trusts
     for it too. *)
  let upstream_tls, trusted =
    match upstream with
    | Some peer ->
        let (p : Tls_peers.peer) = peer () in
        (p.tls, [ p.trusted ])
    | None -> (
        let cert, key = get (Ca.leaf upstream_ca ~now:(now ()) "api.test") in
        match Tls.Config.server ~certificates:(`Single ([ cert ], key)) () with
        | Ok c -> (c, [])
        | Error (`Msg m) -> Alcotest.fail m)
  in
  let upstream_connections = ref 0 in
  let* tls_port =
    start_upstream ~tls:upstream_tls ~connections:upstream_connections ()
  in
  let* plain_port = start_upstream ~connections:upstream_connections () in
  (* Sessions are made in the name of a member of the vault: its creator. *)
  let* maker =
    ok "maker"
      (Store.create_user store ~email:"maker@example.com" ~password_hash:"h"
         ~instance_role:Member)
  in
  let maker = maker.id in
  let* vault =
    ok "vault"
      (Store.create_vault store ~created_by:maker ~name:"main" ~policy:Deny)
  in
  let seal key value =
    ok "credential"
      (Store.set_credential store ~vault_id:vault.id ~key
         ~ciphertext:
           (Crypto.seal dek
              ~context:(Store.credential_context ~vault_id:vault.id ~key)
              value))
  in
  let* () = seal "TOKEN" "secret-token" in
  let* () = seal "KEY" "k\"1" in
  let* _ =
    ok "api"
      (Store.create_service store ~vault_id:vault.id
         (bearer_service ~host:"api.test" ~port:tls_port
            ~substitutions:
              [ sub ~surfaces:[ Substitution.Query; Header; Body ] () ]
            ~substitution_headers:[ "X-Key" ] ~substitution_query_params:[ "q" ]
            "api"))
  in
  let* _ =
    ok "plain"
      (Store.create_service store ~vault_id:vault.id
         (get
            (Service.make ~name:"plain" ~host:"plain.test" ~port:plain_port
               ~auth:
                 (Auth.Api_key
                    { key = "TOKEN"; header = "X-Api-Key"; prefix = "" })
               ())))
  in
  let* _ =
    ok "off"
      (Store.create_service store ~vault_id:vault.id
         (bearer_service ~host:"off.test" ~port:plain_port ~enabled:false "off"))
  in
  let* _ =
    ok "noport"
      (Store.create_service store ~vault_id:vault.id
         (bearer_service ~host:"noport.test" "noport"))
  in
  let* agent =
    ok "agent" (Store.create_agent store ~name:"bot" ~description:"")
  in
  let* () =
    ok "grant" (Store.grant store ~agent_id:agent.id ~vault_id:vault.id)
  in
  let token = Crypto.new_token Crypto.Proxy_session in
  let* session =
    ok "session"
      (Store.create_session store ~label:"job-7" ~agent_id:agent.id
         ~vault_id:vault.id ~token_hash:(Crypto.hash_token token)
         ~created_by:(Some maker) ~now:(now ())
         ~expires_at:
           (Option.get (Ptime.add_span (now ()) (Ptime.Span.of_int_s 3600))))
  in
  let upstream_authenticator =
    X509.Authenticator.chain_of_trust
      ~time:(fun () -> Some (now ()))
      (Ca.certificate upstream_ca :: trusted)
  in
  let cfg : Proxy.config =
    {
      store;
      dek;
      ca;
      upstream_authenticator;
      allow_private;
      resolve;
      oauth =
        Proxy.oauth_http ~authenticator:upstream_authenticator ~allow_private;
      max_body;
      now = clock;
      limits;
      api_url = Some "https://keystile.example";
    }
  in
  let* listener = Proxy.listen loopback in
  let listeners = ref [ listener ] in
  Lwt.async (fun () -> Proxy.accept_loop cfg listener);
  Lwt.finalize
    (fun () ->
      f
        {
          store;
          proxy_port = port_of listener;
          tls_port;
          plain_port;
          ca;
          token;
          session;
          vault;
          maker;
          dek;
          upstream_ca;
          cfg;
          upstream_connections;
          listeners;
        })
    (fun () ->
      Lwt_list.iter_s
        (fun fd ->
          Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit))
        !listeners)

let proxy_auth env = "Basic " ^ Base64.encode_string (env.token ^ ":main")

(* Another session for [agent_id] in the vault "main"; its token. *)
let new_session env ~agent_id =
  let token = Crypto.new_token Crypto.Proxy_session in
  let+ _ =
    ok "session"
      (Store.create_session env.store ~agent_id ~vault_id:env.vault.id
         ~token_hash:(Crypto.hash_token token) ~created_by:(Some env.maker)
         ~now:(now ())
         ~expires_at:
           (Option.get (Ptime.add_span (now ()) (Ptime.Span.of_int_s 3600))))
  in
  token

let plain_get env token =
  Printf.sprintf
    "GET http://plain.test:%d/ HTTP/1.1\r\n\
     Proxy-Authorization: Basic %s\r\n\
     \r\n"
    env.plain_port
    (Base64.encode_string (token ^ ":main"))

(* With [reset], closing the connection resets it. *)
let connect_proxy ?(reset = false) env =
  let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  if reset then Lwt_unix.setsockopt_optint fd Unix.SO_LINGER (Some 0);
  let* () =
    Lwt_unix.connect fd
      (Unix.ADDR_INET (Unix.inet_addr_loopback, env.proxy_port))
  in
  Lwt.return
    (Lwt_io.of_fd ~mode:Lwt_io.Input fd, Lwt_io.of_fd ~mode:Lwt_io.Output fd)

(* Reads a status line and headers, without reading further. *)
let read_head ic =
  let* status = Lwt_io.read_line ic in
  let rec headers acc =
    let* line = Lwt_io.read_line ic in
    if line = "" then Lwt.return (List.rev acc) else headers (line :: acc)
  in
  let+ h = headers [] in
  let code = int_of_string (List.nth (String.split_on_char ' ' status) 1) in
  (code, h)

type response = { status : int; headers : Cohttp.Header.t; body : string }

let read_response ic =
  let* r = Resp.read ic in
  match r with
  | `Ok resp ->
      let reader = Resp.make_body_reader resp ic in
      let+ body = read_body (fun () -> Resp.read_body_chunk reader) in
      {
        status = Cohttp.Code.code_of_status resp.status;
        headers = resp.headers;
        body;
      }
  | `Eof -> Alcotest.fail "no response"
  | `Invalid m -> Alcotest.fail m

let send oc s =
  let* () = Lwt_io.write oc s in
  Lwt_io.flush oc

(* CONNECT, then TLS with the keystile CA. *)
let tunnel env ?(host = "api.test") ?(port = env.tls_port) ?auth ?conn () =
  let* ic, oc =
    match conn with Some c -> Lwt.return c | None -> connect_proxy env
  in
  let auth = Option.value auth ~default:(proxy_auth env) in
  let* () =
    send oc
      (Printf.sprintf
         "CONNECT %s:%d HTTP/1.1\r\n\
          Host: %s:%d\r\n\
          Proxy-Authorization: %s\r\n\
          \r\n"
         host port host port auth)
  in
  let* code, _ = read_head ic in
  if code <> 200 then Lwt.return (Error code)
  else
    let authenticator =
      X509.Authenticator.chain_of_trust
        ~time:(fun () -> Some (now ()))
        [ Ca.certificate env.ca ]
    in
    (* A name that is not a host name for TLS is not checked. *)
    let peer_name =
      Result.bind (Domain_name.of_string host) Domain_name.host
      |> Result.to_option
    in
    let config =
      match Tls.Config.client ~authenticator ?peer_name () with
      | Ok c -> c
      | Error (`Msg m) -> Alcotest.fail m
    in
    let* t = Tls_lwt.Unix.client_of_channels config (ic, oc) in
    let ic, oc = Tls_lwt.of_t t in
    Lwt.return (Ok (Ic.create ic, oc))

let header name j =
  Yojson.Safe.Util.(member "headers" j |> member name |> to_string_option)

let json r = Yojson.Safe.from_string r.body

let logs env =
  ok "logs"
    (Store.list_logs env.store ~vault_id:env.vault.id Store.default_filter)

(* The proxy answers, then writes the log: on PostgreSQL, with more than one
   connection, a read right after the answer may come first. *)
let logs_until env pred =
  let rec go tries =
    let* l = logs env in
    if pred l || tries = 0 then Lwt.return l
    else
      let* () = Lwt_unix.sleep 0.05 in
      go (tries - 1)
  in
  go 40

let contains ~sub s =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(* Fails the test instead of hanging when the proxy stops answering. *)
let e2e ?upstream name f =
  Alcotest_lwt.test_case name `Quick (fun _ () ->
      with_env ?upstream (fun env ->
          Lwt.catch
            (fun () -> Lwt_unix.with_timeout 5. (fun () -> f env))
            (function
              | Lwt_unix.Timeout -> Alcotest.fail "the proxy did not answer"
              | e -> Lwt.fail e)))

let open_tunnel env =
  let+ t = tunnel env () in
  match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c

let member name j = Yojson.Safe.Util.(member name j |> to_string)

let http_tests =
  [
    e2e "requests without a length have no body" (fun env ->
        let* ic, oc = open_tunnel env in
        Lwt_list.iter_s
          (fun meth ->
            let* () =
              send oc
                (Printf.sprintf "%s /x HTTP/1.1\r\nHost: api.test\r\n\r\n" meth)
            in
            let+ r = read_response ic in
            Alcotest.(check int) meth 200 r.status;
            Alcotest.(check string) meth meth (member "method" (json r));
            Alcotest.(check string) meth "" (member "body" (json r)))
          [ "DELETE"; "OPTIONS"; "POST"; "PUT" ]);
    e2e "a GET with a body is forwarded whole" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () =
          send oc
            "GET /a HTTP/1.1\r\n\
             Host: api.test\r\n\
             Content-Length: 3\r\n\
             \r\n\
             abcGET /b HTTP/1.1\r\n\
             Host: api.test\r\n\
             \r\n"
        in
        let* r = read_response ic in
        Alcotest.(check int) "first" 200 r.status;
        Alcotest.(check string) "body" "abc" (member "body" (json r));
        let+ r = read_response ic in
        Alcotest.(check int) "second" 200 r.status;
        Alcotest.(check string) "resource" "/b" (member "resource" (json r)));
    e2e "a bad Content-Length is refused with 400" (fun env ->
        Lwt_list.iter_s
          (fun length ->
            let* ic, oc = open_tunnel env in
            let* () =
              send oc
                (Printf.sprintf
                   "POST /x HTTP/1.1\r\n\
                    Host: api.test\r\n\
                    Content-Length: %s\r\n\
                    \r\n\
                    abc"
                   length)
            in
            let+ r = read_response ic in
            Alcotest.(check int) length 400 r.status)
          [ "+3"; "0x3"; "3, 4"; "abc"; "" ]);
    e2e "Expect: 100-continue" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () =
          send oc
            "POST /x HTTP/1.1\r\n\
             Host: api.test\r\n\
             Expect: 100-continue\r\n\
             Content-Length: 3\r\n\
             \r\n"
        in
        let* r = Resp.read ic in
        (match r with
        | `Ok r ->
            Alcotest.(check int)
              "interim" 100
              (Cohttp.Code.code_of_status r.status)
        | _ -> Alcotest.fail "no interim response");
        let* () = send oc "abc" in
        let* r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check string) "body" "abc" (member "body" (json r));
        Alcotest.(check (option string))
          "no expect upstream" None
          (header "expect" (json r));
        let* () = send oc "GET /next HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "next" 200 r.status);
    e2e "informational responses from upstream are skipped" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () = send oc "GET /early HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let* r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check string) "resource" "/early" (member "resource" (json r));
        let* () = send oc "GET /next HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "next" 200 r.status);
    e2e "a head of 48 KiB from upstream is relayed" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () = send oc "GET /big-head HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check string)
          "resource" "/big-head"
          (member "resource" (json r)));
    e2e "a head from upstream that does not end gives 502" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () =
          send oc "GET /endless-head HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let+ r = read_response ic in
        Alcotest.(check int) "status" 502 r.status;
        Alcotest.(check (option string))
          "code" (Some "upstream_error")
          (Cohttp.Header.get r.headers "x-keystile-error"));
    e2e "a chunk line from upstream that does not end is cut" (fun env ->
        endless_chunk_written := false;
        let* ic, oc = open_tunnel env in
        let* () =
          send oc "GET /endless-chunk HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let* (_ : string) =
          let rec drain () =
            let* s = Ic.read ic 65536 in
            if s = "" then Lwt.return "" else drain ()
          in
          Lwt.catch drain (fun _ -> Lwt.return "")
        in
        Alcotest.(check bool) "cut before the end" false !endless_chunk_written;
        let+ l = logs_until env (fun l -> l <> []) in
        match l with
        | r :: _ ->
            Alcotest.(check (option string))
              "logged"
              (Some "a line of the response body from upstream is too long")
              r.error
        | [] -> Alcotest.fail "no log");
    e2e "a chunk line from the agent that does not end gives 400" (fun env ->
        let* ic, oc = open_tunnel env in
        Lwt.async (fun () ->
            Lwt.catch
              (fun () ->
                let* () =
                  send oc
                    "POST /x HTTP/1.1\r\n\
                     Host: api.test\r\n\
                     Transfer-Encoding: chunked\r\n\
                     \r\n"
                in
                let a = String.make (64 * 1024) 'a' in
                let rec go i =
                  if i = 0 then Lwt.return_unit
                  else
                    let* () = send oc a in
                    go (i - 1)
                in
                go 128)
              (fun _ -> Lwt.return_unit));
        let+ r =
          Lwt.catch
            (fun () ->
              let+ r = Resp.read ic in
              match r with
              | `Ok r -> Some (Cohttp.Code.code_of_status r.status)
              | _ -> None)
            (fun _ -> Lwt.return_none)
        in
        match r with
        | None -> () (* closed *)
        | Some status -> Alcotest.(check int) "status" 400 status);
    e2e "a chunk of 1 MiB without a line break goes both ways" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () =
          send oc
            (Printf.sprintf
               "POST /x HTTP/1.1\r\n\
                Host: api.test\r\n\
                Transfer-Encoding: chunked\r\n\
                \r\n\
                %x\r\n\
                %s\r\n\
                0\r\n\
                \r\n"
               (String.length one_chunk) one_chunk)
        in
        let* r = read_response ic in
        Alcotest.(check int) "request" 200 r.status;
        Alcotest.(check bool)
          "request body" true
          (member "body" (json r) = one_chunk);
        let* () = send oc "GET /one-chunk HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "response" 200 r.status;
        Alcotest.(check bool) "response body" true (r.body = one_chunk));
    e2e "the Host in a tunnel is the CONNECT host" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () = send oc "GET / HTTP/1.1\r\nHost: evil.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check (option string))
          "host"
          (Some (Printf.sprintf "api.test:%d" env.tls_port))
          (header "host" (json r)));
    e2e "a service without a port is for HTTPS on 443 only" (fun env ->
        let* t = tunnel env ~host:"noport.test" () in
        Alcotest.(check bool) "other port" true (t = Error 403);
        let* ic, oc = connect_proxy env in
        let* () =
          send oc
            (Printf.sprintf
               "GET http://noport.test:%d/ HTTP/1.1\r\n\
                Proxy-Authorization: %s\r\n\
                \r\n"
               env.plain_port (proxy_auth env))
        in
        let+ r = read_response (Ic.create ic) in
        Alcotest.(check int) "plain http" 403 r.status;
        Alcotest.(check (option string))
          "code" (Some "host_not_allowed")
          (Cohttp.Header.get r.headers "x-keystile-error"));
    e2e "a refused host names where to propose a service" (fun env ->
        let refused () =
          let* ic, oc = connect_proxy env in
          let* () =
            send oc
              (Printf.sprintf
                 "GET http://unknown.test:%d/ HTTP/1.1\r\n\
                  Proxy-Authorization: %s\r\n\
                  \r\n"
                 env.plain_port (proxy_auth env))
          in
          let+ r = read_response (Ic.create ic) in
          Alcotest.(check int) "refused" 403 r.status;
          Yojson.Safe.Util.member "proposals_url" (json r)
        in
        let* url = refused () in
        Alcotest.(check string)
          "proposals_url" "https://keystile.example/api/v1/session/proposals"
          (Yojson.Safe.Util.to_string url);
        let* _ =
          ok "turn off"
            (Store.update_vault env.store ~vault_id:env.vault.id
               ~proposals_enabled:false ())
        in
        let+ url = refused () in
        Alcotest.(check bool) "none when turned off" true (url = `Null));
  ]

(* An agent token for "bot", made by an owner; the token and the owner. *)
let new_agent_token env =
  let* owner =
    ok "owner"
      (Store.create_user env.store ~email:"owner@example.com" ~password_hash:"h"
         ~instance_role:Owner)
  in
  let* agent = ok "agent" (Store.get_agent env.store "bot") in
  let token = Crypto.new_token Crypto.Agent in
  let+ k =
    ok "agent token"
      (Store.create_agent_token env.store ~agent_id:agent.id ~name:"prod"
         ~token_hash:(Crypto.hash_token token) ~created_by:owner.id
         ~expires_at:None)
  in
  (token, k, owner, agent)

let basic token vault =
  "Basic "
  ^ Base64.encode_string
      (match vault with Some v -> token ^ ":" ^ v | None -> token)

let agent_token_tests =
  [
    e2e "an agent token picks the vault of the proxy URL" (fun env ->
        let* token, k, _, _ = new_agent_token env in
        let* t = tunnel env ~auth:(basic token (Some "main")) () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let* () = send oc "GET /v1/x HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let* r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check (option string))
          "credential" (Some "Bearer secret-token")
          (header "authorization" (json r));
        Alcotest.(check (option string))
          "no proxy auth" None
          (header "proxy-authorization" (json r));
        let injected =
          List.exists (fun (l : Store.log_entry) -> l.decision = "injected")
        in
        let* logs = logs_until env injected in
        let l =
          List.find (fun (l : Store.log_entry) -> l.decision = "injected") logs
        in
        Alcotest.(check (option string)) "session" None l.session_id;
        Alcotest.(check (option string)) "token id" (Some k.id) l.agent_token_id;
        Alcotest.(check (option string))
          "token name" (Some "prod") l.agent_token_name;
        Alcotest.(check string) "agent" "bot" l.agent_name;
        let+ k' = ok "list" (Store.list_agent_tokens env.store ()) in
        Alcotest.(check bool)
          "last used" true
          ((List.hd k').last_used_at <> None));
    e2e "an agent token is refused the same way wherever it cannot go"
      (fun env ->
        let* token, _, _, _ = new_agent_token env in
        let* _ =
          ok "other"
            (Store.create_vault env.store ~created_by:env.maker ~name:"other"
               ~policy:Passthrough)
        in
        let refused what auth =
          let* ic, oc = connect_proxy env in
          let* () =
            send oc
              (Printf.sprintf
                 "GET http://plain.test:%d/ HTTP/1.1\r\n\
                  Proxy-Authorization: %s\r\n\
                  \r\n"
                 env.plain_port auth)
          in
          let+ r = read_response (Ic.create ic) in
          Alcotest.(check int) what 407 r.status;
          r.body
        in
        let* none = refused "no vault" (basic token None) in
        let* bearer = refused "bearer" ("Bearer " ^ token) in
        let* other = refused "no access" (basic token (Some "other")) in
        let* missing = refused "no such vault" (basic token (Some "nope")) in
        let* wrong =
          refused "unknown token"
            (basic (Crypto.new_token Crypto.Agent) (Some "main"))
        in
        List.iter
          (fun (what, b) -> Alcotest.(check string) what none b)
          [
            ("bearer", bearer);
            ("no access", other);
            ("no such vault", missing);
            ("unknown token", wrong);
          ];
        Alcotest.(check bool)
          "names no vault" false
          (contains ~sub:"other" other || contains ~sub:"nope" missing);
        let+ logs = logs env in
        Alcotest.(check int) "nothing logged" 0 (List.length logs));
    e2e "removing the access stops an open tunnel" (fun env ->
        let* token, _, _, agent = new_agent_token env in
        let* t = tunnel env ~auth:(basic token (Some "main")) () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let req = "GET / HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let* () = send oc req in
        let* r = read_response ic in
        Alcotest.(check int) "before" 200 r.status;
        let* () =
          ok "revoke"
            (Store.revoke_grant env.store ~agent_id:agent.id
               ~vault_id:env.vault.id ~now:(now ()))
        in
        let* () = send oc req in
        let* r = read_response ic in
        Alcotest.(check int) "after" 407 r.status;
        let* () =
          ok "grant again"
            (Store.grant env.store ~agent_id:agent.id ~vault_id:env.vault.id)
        in
        (* Unlike a session, the token comes back with the access. *)
        let+ t = tunnel env ~auth:(basic token (Some "main")) () in
        Alcotest.(check bool) "granted again" true (Result.is_ok t));
    e2e "revoking the token or demoting its maker stops an open tunnel"
      (fun env ->
        let* token, k, owner, agent = new_agent_token env in
        let open_one auth =
          let+ t = tunnel env ~auth () in
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let req = "GET / HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let* ic, oc = open_one (basic token (Some "main")) in
        let* () =
          ok "revoke"
            (Store.delete_agent_token env.store ~agent_id:agent.id k.id)
        in
        let* () = send oc req in
        let* r = read_response ic in
        Alcotest.(check int) "revoked" 407 r.status;
        let token = Crypto.new_token Crypto.Agent in
        let* _ =
          ok "another"
            (Store.create_agent_token env.store ~agent_id:agent.id ~name:"next"
               ~token_hash:(Crypto.hash_token token) ~created_by:owner.id
               ~expires_at:None)
        in
        let* ic, oc = open_one (basic token (Some "main")) in
        (* An owner is kept, so that the maker can stop being one. *)
        let* _ =
          ok "second owner"
            (Store.create_user env.store ~email:"second@example.com"
               ~password_hash:"h" ~instance_role:Owner)
        in
        let* _ =
          ok "demote" (Store.set_instance_role env.store owner.id Member)
        in
        let* () = send oc req in
        let+ r = read_response ic in
        Alcotest.(check int) "maker demoted" 407 r.status);
    Alcotest_lwt.test_case "a request in a tunnel records the token's use"
      `Quick (fun _ () ->
        (* The proxy's clock, which the test moves on. *)
        let offset = ref 0 in
        let clock () =
          Option.get (Ptime.add_span (now ()) (Ptime.Span.of_int_s !offset))
        in
        with_env ~clock (fun env ->
            let* token, k, _, _ = new_agent_token env in
            let last_used () =
              let+ l = ok "list" (Store.list_agent_tokens env.store ()) in
              Option.get
                (List.find (fun (x : Store.agent_token) -> x.id = k.id) l)
                  .last_used_at
            in
            let* t = tunnel env ~auth:(basic token (Some "main")) () in
            let ic, oc =
              match t with
              | Ok c -> c
              | Error c -> Alcotest.failf "CONNECT: %d" c
            in
            let* first = last_used () in
            let req = "GET / HTTP/1.1\r\nHost: api.test\r\n\r\n" in
            let* () = send oc req in
            let* r = read_response ic in
            Alcotest.(check int) "first" 200 r.status;
            let* same = last_used () in
            Alcotest.(check bool)
              "not written again within 10 minutes" true
              (Ptime.equal first same);
            offset := 11 * 60;
            let* () = send oc req in
            let* r = read_response ic in
            Alcotest.(check int) "second" 200 r.status;
            let+ later = last_used () in
            Alcotest.(check bool)
              "moved on" true
              (Ptime.Span.to_int_s (Ptime.diff later first) >= Some (10 * 60))));
    e2e "a refused host does not name proposals to an agent token" (fun env ->
        let* token, _, _, _ = new_agent_token env in
        let* ic, oc = connect_proxy env in
        let* () =
          send oc
            (Printf.sprintf
               "GET http://unknown.test:%d/ HTTP/1.1\r\n\
                Proxy-Authorization: %s\r\n\
                \r\n"
               env.plain_port
               (basic token (Some "main")))
        in
        let+ r = read_response (Ic.create ic) in
        Alcotest.(check int) "refused" 403 r.status;
        Alcotest.(check bool)
          "no proposals_url" true
          (Yojson.Safe.Util.member "proposals_url" (json r) = `Null));
  ]

let e2e_tests =
  [
    e2e "CONNECT injects the credential" (fun env ->
        let* t = tunnel env () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let* () =
          send oc
            "GET /v1/x?q=__KEY__ HTTP/1.1\r\n\
             Host: api.test\r\n\
             Authorization: Bearer fake\r\n\
             X-Key: __KEY__\r\n\
             \r\n"
        in
        let* r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        let j = json r in
        Alcotest.(check (option string))
          "authorization" (Some "Bearer secret-token")
          (header "authorization" j);
        Alcotest.(check (option string))
          "header" (Some "k\"1") (header "x-key" j);
        Alcotest.(check string)
          "resource" "/v1/x?q=k%221"
          Yojson.Safe.Util.(member "resource" j |> to_string);
        (* A second request on the same connection. *)
        let body = "{\"k\":\"__KEY__\"}" in
        let* () =
          send oc
            (Printf.sprintf
               "POST /x HTTP/1.1\r\n\
                Host: api.test\r\n\
                Content-Type: application/json\r\n\
                Content-Length: %d\r\n\
                \r\n\
                %s"
               (String.length body) body)
        in
        let* r = read_response ic in
        Alcotest.(check string)
          "body" "{\"k\":\"k\\\"1\"}"
          Yojson.Safe.Util.(member "body" (json r) |> to_string);
        let+ logs = logs_until env (fun l -> List.length l >= 2) in
        Alcotest.(check (list string))
          "decisions" [ "injected"; "injected" ]
          (List.map (fun (l : Store.log_entry) -> l.decision) logs);
        Alcotest.(check (list (option string)))
          "the session's label"
          [ Some "job-7"; Some "job-7" ]
          (List.map (fun (l : Store.log_entry) -> l.session_label) logs);
        Alcotest.(check (list string))
          "keys" [ "KEY"; "TOKEN" ]
          (List.sort compare (List.hd logs).credential_keys));
    e2e "a placeholder where it is not replaced is refused" (fun env ->
        (* An upstream that shows back the path or a header would show the
           credential to the agent. *)
        let refused req =
          (* keystile closes the connection after refusing a request. *)
          let* t = tunnel env () in
          let ic, oc =
            match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
          in
          let* () = send oc req in
          let+ r = read_response ic in
          Alcotest.(check int) "status" 400 r.status;
          Alcotest.(check (option string))
            "error" (Some "placeholder_not_allowed")
            (Cohttp.Header.get r.headers "x-keystile-error");
          Alcotest.(check bool)
            "not sent upstream" false
            (contains ~sub:"k\"1" r.body || contains ~sub:"k%221" r.body)
        in
        let* () =
          refused "GET /echo/__KEY__ HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let* () =
          refused "GET / HTTP/1.1\r\nHost: api.test\r\nX-Debug: __KEY__\r\n\r\n"
        in
        let* () =
          refused "GET /?echo=__KEY__ HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let* () =
          refused "GET /?echo=1;q=__KEY__ HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let+ logs = logs_until env (fun l -> List.length l >= 4) in
        Alcotest.(check (list string))
          "decisions"
          [ "denied"; "denied"; "denied"; "denied" ]
          (List.map (fun (l : Store.log_entry) -> l.decision) logs));
    e2e "no token gives 407" (fun env ->
        let* ic, oc = connect_proxy env in
        let* () =
          send oc "CONNECT api.test:443 HTTP/1.1\r\nHost: api.test:443\r\n\r\n"
        in
        let+ code, headers = read_head ic in
        Alcotest.(check int) "status" 407 code;
        Alcotest.(check bool)
          "error header" true
          (List.mem "x-keystile-error: proxy_auth_required"
             (List.map String.lowercase_ascii headers)));
    e2e "wrong vault gives 407" (fun env ->
        let+ t =
          tunnel env
            ~auth:("Basic " ^ Base64.encode_string (env.token ^ ":other"))
            ()
        in
        Alcotest.(check bool) "refused" true (t = Error 407));
    e2e "unknown host is denied at CONNECT" (fun env ->
        let* t = tunnel env ~host:"other.test" () in
        Alcotest.(check bool) "refused" true (t = Error 403);
        let+ logs = logs_until env (fun l -> l <> []) in
        match logs with
        | [ l ] ->
            Alcotest.(check string) "decision" "denied" l.decision;
            Alcotest.(check string) "host" "other.test" l.host
        | _ -> Alcotest.fail "one log row expected");
    e2e "disabled service is denied" (fun env ->
        let* t = tunnel env ~host:"off.test" () in
        Alcotest.(check bool) "refused at CONNECT" true (t = Error 403);
        let* ic, oc = connect_proxy env in
        let* () =
          send oc
            (Printf.sprintf
               "GET http://off.test:%d/ HTTP/1.1\r\n\
                Proxy-Authorization: %s\r\n\
                \r\n"
               env.plain_port (proxy_auth env))
        in
        let+ code, headers = read_head ic in
        Alcotest.(check int) "status" 403 code;
        Alcotest.(check bool)
          "error header" true
          (List.mem "x-keystile-error: service_disabled"
             (List.map String.lowercase_ascii headers)));
    e2e "dot segments are refused with 400" (fun env ->
        let* t = tunnel env () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let* () =
          send oc "GET /a/%2e%2e/admin HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let* r = read_response ic in
        Alcotest.(check int) "status" 400 r.status;
        let denied =
          List.exists (fun (l : Store.log_entry) -> l.decision = "denied")
        in
        let+ logs = logs_until env denied in
        Alcotest.(check bool) "logged as denied" true (denied logs));
    e2e "a stray % is refused with 400" (fun env ->
        let* t = tunnel env () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let* () =
          send oc "GET /a/%2%45%2%45/admin HTTP/1.1\r\nHost: api.test\r\n\r\n"
        in
        let* r = read_response ic in
        Alcotest.(check int) "stray %" 400 r.status;
        let* ic, oc = open_tunnel env in
        let* () = send oc "GET /a%2Fb/x HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "encoded /" 200 r.status;
        Alcotest.(check string)
          "sent as it came" "/a%2Fb/x"
          Yojson.Safe.Util.(member "resource" (json r) |> to_string));
    e2e "a service row that does not decode leaves the others working"
      (fun env ->
        let* () =
          ok "broken"
            (Store.in_transaction env.store
               (fun (module C : Caqti_lwt.CONNECTION) ->
                 C.exec
                   (Caqti_request.Infix.(Caqti_type.(unit ->. unit))
                      ~oneshot:true
                      "UPDATE services SET auth = 'not json' WHERE name = \
                       'noport'")
                   ()))
        in
        let* ic, oc = open_tunnel env in
        let* () = send oc "GET /v1/x HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let+ r = read_response ic in
        Alcotest.(check int) "status" 200 r.status);
    (* PostgreSQL refuses text that is not UTF-8: the row is still written,
       with the bytes as %XX. *)
    e2e "a path that is not UTF-8 is logged" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () = send oc "GET /x\xff HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let* _ = read_response ic in
        let logged =
          List.exists (fun (l : Store.log_entry) -> l.path = "/x%FF")
        in
        let+ logs = logs_until env logged in
        Alcotest.(check (list string))
          "paths" [ "/x%FF" ]
          (List.map (fun (l : Store.log_entry) -> l.path) logs));
    e2e "a revoked session stops an open tunnel" (fun env ->
        let* t = tunnel env () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let req = "GET / HTTP/1.1\r\nHost: api.test\r\n\r\n" in
        let* () = send oc req in
        let* r = read_response ic in
        Alcotest.(check int) "before" 200 r.status;
        let* () =
          ok "revoke"
            (Store.revoke_session env.store env.session.id ~now:(now ()))
        in
        let* () = send oc req in
        let+ r = read_response ic in
        Alcotest.(check int) "after" 407 r.status);
    e2e "plain HTTP in absolute form" (fun env ->
        let* ic, oc = connect_proxy env in
        let* () =
          send oc
            (Printf.sprintf
               "GET http://plain.test:%d/a?b=1 HTTP/1.1\r\n\
                Host: plain.test:%d\r\n\
                Proxy-Authorization: %s\r\n\
                \r\n"
               env.plain_port env.plain_port (proxy_auth env))
        in
        let+ r = read_response (Ic.create ic) in
        Alcotest.(check int) "status" 200 r.status;
        let j = json r in
        Alcotest.(check (option string))
          "api key" (Some "secret-token") (header "x-api-key" j);
        Alcotest.(check (option string))
          "no proxy auth" None
          (header "proxy-authorization" j);
        Alcotest.(check string)
          "resource" "/a?b=1"
          Yojson.Safe.Util.(member "resource" j |> to_string));
    Alcotest_lwt.test_case "private addresses are refused" `Quick (fun _ () ->
        with_env ~allow_private:[] (fun env ->
            let* ic, oc = connect_proxy env in
            let* () =
              send oc
                (Printf.sprintf
                   "GET http://plain.test:%d/ HTTP/1.1\r\n\
                    Proxy-Authorization: %s\r\n\
                    \r\n"
                   env.plain_port (proxy_auth env))
            in
            let* r = read_response (Ic.create ic) in
            Alcotest.(check int) "status" 403 r.status;
            Alcotest.(check (option string))
              "code" (Some "forbidden_address")
              (Cohttp.Header.get r.headers "x-keystile-error");
            let+ logs = logs_until env (fun l -> l <> []) in
            Alcotest.(check (list string))
              "decisions" [ "denied" ]
              (List.map (fun (l : Store.log_entry) -> l.decision) logs)));
    (* The proxy checks the address that the name resolves to, and connects
       to that address: a name that a DNS server points at a private address
       (DNS rebinding) is refused unless that address is allowed. *)
    Alcotest_lwt.test_case "allowed private blocks, after resolving" `Quick
      (fun _ () ->
        let get ~allow ~addrs =
          with_env
            ~allow_private:
              (List.map
                 (fun s -> Result.get_ok (Address.prefix_of_string s))
                 allow)
            ~resolve:(fun _ -> Lwt.return (List.map Ipaddr.of_string_exn addrs))
            (fun env ->
              let* ic, oc = connect_proxy env in
              let* () =
                send oc
                  (Printf.sprintf
                     "GET http://plain.test:%d/ HTTP/1.1\r\n\
                      Proxy-Authorization: %s\r\n\
                      \r\n"
                     env.plain_port (proxy_auth env))
              in
              let+ r = read_response (Ic.create ic) in
              r.status)
        in
        (* The name resolves to loopback, which another block does not
           allow. *)
        let* status = get ~allow:[ "10.0.0.0/8" ] ~addrs:[ "127.0.0.1" ] in
        Alcotest.(check int) "another block" 403 status;
        let* status = get ~allow:[ "127.0.0.1" ] ~addrs:[ "127.0.0.1" ] in
        Alcotest.(check int) "allowed" 200 status;
        (* Of the addresses, only an allowed one is used. *)
        let+ status =
          get ~allow:[ "127.0.0.0/8" ] ~addrs:[ "10.9.9.9"; "127.0.0.1" ]
        in
        Alcotest.(check int) "the allowed address" 200 status);
    e2e "upstream names that TLS cannot check give 502" (fun env ->
        (* "api.123" is a valid target, but not a host name for TLS: its last
           label is all digits. The upstream's certificate is for api.test;
           without a name to check, any certificate from a trusted CA would
           pass. *)
        let* _ =
          ok "passthrough"
            (Store.update_vault env.store ~vault_id:env.vault.id
               ~policy:Passthrough ())
        in
        let* t = tunnel env ~host:"api.123" () in
        let ic, oc =
          match t with Ok c -> c | Error c -> Alcotest.failf "CONNECT: %d" c
        in
        let* () = send oc "GET /x HTTP/1.1\r\nHost: api.123\r\n\r\n" in
        let* r = read_response ic in
        Alcotest.(check int) "status" 502 r.status;
        Alcotest.(check (option string))
          "code" (Some "upstream_error")
          (Cohttp.Header.get r.headers "x-keystile-error");
        let+ logs =
          logs_until env
            (List.exists (fun (l : Store.log_entry) -> l.meth = "GET"))
        in
        Alcotest.(check (list (option string)))
          "reason"
          [ Some "api.123 is not a host name that TLS can verify" ]
          (List.filter_map
             (fun (l : Store.log_entry) ->
               if l.meth = "GET" then Some l.error else None)
             logs));
    Alcotest_lwt.test_case "large bodies are refused" `Quick (fun _ () ->
        with_env ~max_body:16 (fun env ->
            let* t = tunnel env () in
            let ic, oc =
              match t with
              | Ok c -> c
              | Error c -> Alcotest.failf "CONNECT: %d" c
            in
            let body = String.make 32 'x' in
            let* () =
              send oc
                (Printf.sprintf
                   "POST /x HTTP/1.1\r\n\
                    Host: api.test\r\n\
                    Content-Length: %d\r\n\
                    \r\n\
                    %s"
                   (String.length body) body)
            in
            let+ r = read_response ic in
            Alcotest.(check int) "status" 413 r.status));
    Alcotest_lwt.test_case "connections that do not authenticate are closed"
      `Quick (fun _ () ->
        let limits =
          { Proxy.default_limits with auth_timeout = 0.2; header_timeout = 30. }
        in
        with_env ~limits (fun env ->
            (* Nothing at all, then half of a request's headers. *)
            let closed what first =
              let* ic, oc = connect_proxy env in
              let* () = send oc first in
              let+ rest = Lwt_unix.with_timeout 2. (fun () -> Lwt_io.read ic) in
              Alcotest.(check string) what "" rest
            in
            let* () = closed "silent" "" in
            let* () =
              closed "slow headers" "GET http://plain.test/ HTTP/1.1\r\nHost: p"
            in
            (* After an authenticated request, the longer wait applies. *)
            let* ic, oc = connect_proxy env in
            let ic = Ic.create ic in
            let request =
              Printf.sprintf
                "GET http://plain.test:%d/ HTTP/1.1\r\n\
                 Proxy-Authorization: %s\r\n\
                 \r\n"
                env.plain_port (proxy_auth env)
            in
            let* () = send oc request in
            let* r = read_response ic in
            Alcotest.(check int) "first" 200 r.status;
            let* () = Lwt_unix.sleep 0.5 in
            let* () = send oc request in
            let+ r = Lwt_unix.with_timeout 2. (fun () -> read_response ic) in
            Alcotest.(check int) "still open" 200 r.status));
    Alcotest_lwt.test_case "idle connections are closed" `Quick (fun _ () ->
        let limits =
          { Proxy.default_limits with auth_timeout = 30.; header_timeout = 0.2 }
        in
        with_env ~limits (fun env ->
            let* ic, oc = connect_proxy env in
            let* () =
              send oc
                (Printf.sprintf
                   "GET http://plain.test:%d/ HTTP/1.1\r\n\
                    Proxy-Authorization: %s\r\n\
                    \r\n"
                   env.plain_port (proxy_auth env))
            in
            let ic = Ic.create ic in
            let* r = read_response ic in
            Alcotest.(check int) "status" 200 r.status;
            let+ rest = Lwt_unix.with_timeout 2. (fun () -> Ic.read ic 1) in
            Alcotest.(check string) "closed" "" rest));
    Alcotest_lwt.test_case "an agent's connections are limited" `Quick
      (fun _ () ->
        let limits =
          { Proxy.default_limits with max_connections_per_agent = 1 }
        in
        with_env ~limits (fun env ->
            let* second_session =
              new_session env ~agent_id:env.session.agent_id
            in
            let* other_agent =
              ok "other agent"
                (Store.create_agent env.store ~name:"other" ~description:"")
            in
            let* () =
              ok "grant"
                (Store.grant env.store ~agent_id:other_agent.id
                   ~vault_id:env.vault.id)
            in
            let* other_session = new_session env ~agent_id:other_agent.id in
            let get token =
              let* ic, oc = connect_proxy env in
              let* () = send oc (plain_get env token) in
              let ic = Ic.create ic in
              let+ r = Lwt_unix.with_timeout 2. (fun () -> read_response ic) in
              (r, oc)
            in
            let* first, first_oc = get env.token in
            Alcotest.(check int) "first" 200 first.status;
            let* same, _ = get env.token in
            Alcotest.(check int) "same session" 429 same.status;
            Alcotest.(check (option string))
              "code" (Some "too_many_connections")
              (Cohttp.Header.get same.headers "x-keystile-error");
            (* Another session of the same agent shares its places. *)
            let* second, _ = get second_session in
            Alcotest.(check int) "same agent" 429 second.status;
            let* other, _ = get other_session in
            Alcotest.(check int) "another agent" 200 other.status;
            let* () = Lwt_io.close first_oc in
            let* () = Lwt_unix.sleep 0.1 in
            let+ third, _ = get second_session in
            Alcotest.(check int) "after the first closes" 200 third.status));
    Alcotest_lwt.test_case "an agent may hold 64 connections by default" `Quick
      (fun _ () ->
        with_env (fun env ->
            let get () =
              let* ic, oc = connect_proxy env in
              let* () = send oc (plain_get env env.token) in
              let ic = Ic.create ic in
              let+ r = Lwt_unix.with_timeout 5. (fun () -> read_response ic) in
              (r, oc)
            in
            (* Kept alive, so each one keeps its place. *)
            let* held =
              Lwt_list.map_s (fun _ -> get ()) (List.init 64 Fun.id)
            in
            List.iteri
              (fun i ((r : response), _) ->
                Alcotest.(check int)
                  (Printf.sprintf "connection %d" (i + 1))
                  200 r.status)
              held;
            let* over, _ = get () in
            Alcotest.(check int) "connection 65" 429 over.status;
            Lwt_list.iter_s (fun (_, oc) -> Lwt_io.close oc) held));
    Alcotest_lwt.test_case "a full listener warns once a minute" `Quick
      (fun _ () ->
        let warnings = ref 0 in
        let reporter =
          {
            Logs.report =
              (fun src level ~over k _ ->
                if src == Listener.src && level = Logs.Warning then
                  incr warnings;
                over ();
                k ());
          }
        in
        let old_reporter = Logs.reporter () in
        let old_level = Logs.Src.level Listener.src in
        Logs.set_reporter reporter;
        Logs.Src.set_level Listener.src (Some Logs.Warning);
        let* fd = Listener.listen loopback in
        let port = port_of fd in
        Lwt.async (fun () ->
            Listener.accept_loop ~name:"test" ~max_connections:1 fd
              (fun client _ ->
                (* Holds the connection until the client closes it. *)
                let ic = Lwt_io.of_fd ~mode:Lwt_io.Input client in
                let* _ = Lwt_io.read ic in
                Lwt_unix.close client));
        let open_one () =
          let c = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
          let+ () =
            Lwt_unix.connect c (Unix.ADDR_INET (Unix.inet_addr_loopback, port))
          in
          c
        in
        (* Each time one closes, the next is accepted and the listener is
           full again. *)
        let* first = open_one () in
        let* () = Lwt_unix.sleep 0.05 in
        let* rest = Lwt_list.map_s (fun _ -> open_one ()) [ 1; 2; 3; 4 ] in
        let* () =
          Lwt_list.iter_s
            (fun c ->
              let* () = Lwt_unix.close c in
              Lwt_unix.sleep 0.05)
            (first :: rest)
        in
        let warned = !warnings in
        Logs.set_reporter old_reporter;
        Logs.Src.set_level Listener.src old_level;
        let+ () = Lwt_unix.close fd in
        Alcotest.(check int) "warnings" 1 warned);
    Alcotest_lwt.test_case "a slow upstream gives 504" `Quick (fun _ () ->
        let limits = { Proxy.default_limits with response_timeout = 0.2 } in
        with_env ~limits (fun env ->
            (* Accepts in the kernel's queue, never answers. *)
            let* silent = Proxy.listen loopback in
            let* _ =
              ok "slow"
                (Store.create_service env.store ~vault_id:env.vault.id
                   (get
                      (Service.make ~name:"slow" ~host:"slow.test"
                         ~port:(port_of silent)
                         ~auth:
                           (Auth.Api_key
                              {
                                key = "TOKEN";
                                header = "X-Api-Key";
                                prefix = "";
                              })
                         ())))
            in
            let* ic, oc = connect_proxy env in
            let* () =
              send oc
                (Printf.sprintf
                   "GET http://slow.test:%d/ HTTP/1.1\r\n\
                    Proxy-Authorization: %s\r\n\
                    \r\n"
                   (port_of silent) (proxy_auth env))
            in
            let* r =
              Lwt_unix.with_timeout 5. (fun () -> read_response (Ic.create ic))
            in
            let* () = Lwt_unix.close silent in
            Alcotest.(check int) "status" 504 r.status;
            Alcotest.(check (option string))
              "code" (Some "upstream_timeout")
              (Cohttp.Header.get r.headers "x-keystile-error");
            Lwt.return_unit));
    Alcotest_lwt.test_case "informational responses do not extend the timeout"
      `Quick (fun _ () ->
        let limits = { Proxy.default_limits with response_timeout = 0.3 } in
        with_env ~limits (fun env ->
            (* Sends 103 every 50 ms and never a final response. *)
            let* hinting = Proxy.listen loopback in
            let stop = ref false in
            Lwt.async (fun () ->
                Lwt.catch
                  (fun () ->
                    let* client, _ = Lwt_unix.accept hinting in
                    let oc = Lwt_io.of_fd ~mode:Lwt_io.output client in
                    let rec hint () =
                      if !stop then Lwt_unix.close client
                      else
                        let* () =
                          Lwt_io.write oc
                            "HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\n"
                        in
                        let* () = Lwt_io.flush oc in
                        let* () = Lwt_unix.sleep 0.05 in
                        hint ()
                    in
                    hint ())
                  (fun _ -> Lwt.return_unit));
            let* _ =
              ok "hinting"
                (Store.create_service env.store ~vault_id:env.vault.id
                   (get
                      (Service.make ~name:"hinting" ~host:"hinting.test"
                         ~port:(port_of hinting)
                         ~auth:
                           (Auth.Api_key
                              {
                                key = "TOKEN";
                                header = "X-Api-Key";
                                prefix = "";
                              })
                         ())))
            in
            let* ic, oc = connect_proxy env in
            let* () =
              send oc
                (Printf.sprintf
                   "GET http://hinting.test:%d/ HTTP/1.1\r\n\
                    Proxy-Authorization: %s\r\n\
                    \r\n"
                   (port_of hinting) (proxy_auth env))
            in
            let* r =
              Lwt_unix.with_timeout 5. (fun () -> read_response (Ic.create ic))
            in
            stop := true;
            let* () = Lwt_unix.close hinting in
            Alcotest.(check int) "status" 504 r.status;
            Alcotest.(check (option string))
              "code" (Some "upstream_timeout")
              (Cohttp.Header.get r.headers "x-keystile-error");
            Lwt.return_unit));
    Alcotest_lwt.test_case "connections over the limit wait" `Quick (fun _ () ->
        let limits = { Proxy.default_limits with max_connections = 1 } in
        with_env ~limits (fun env ->
            let request =
              Printf.sprintf
                "GET http://plain.test:%d/ HTTP/1.1\r\n\
                 Proxy-Authorization: %s\r\n\
                 \r\n"
                env.plain_port (proxy_auth env)
            in
            let* _, first = connect_proxy env in
            let* () = Lwt_unix.sleep 0.1 in
            let* ic, oc = connect_proxy env in
            let* () = send oc request in
            let ic = Ic.create ic in
            let response = read_response ic in
            let* early =
              Lwt.pick
                [
                  (let+ () = Lwt_unix.sleep 0.3 in
                   false);
                  (let+ _ = Lwt.protected response in
                   true);
                ]
            in
            Alcotest.(check bool) "waits while the first is open" false early;
            let* () = Lwt_io.close first in
            let+ r = Lwt_unix.with_timeout 5. (fun () -> response) in
            Alcotest.(check int) "served once it closes" 200 r.status));
  ]

(* Messages byte for byte, whole and cut off, with an upstream that the test
   scripts, over TLS and over plain HTTP. *)

type script = {
  serve : Lwt_io.input_channel -> Lwt_io.output_channel -> unit Lwt.t;
      (** One connection, which closes when it returns. *)
  reset : bool;  (** Whether it closes with a reset. *)
}

(* A service on [scripted.test] for the upstream that [script] plays; its
   port, and the connections it accepted. *)
let scripted env ~tls ?(substitutions = []) script =
  let* listener = Proxy.listen loopback in
  env.listeners := listener :: !(env.listeners);
  let port = port_of listener and connections = ref 0 in
  let cert, key = get (Ca.leaf env.upstream_ca ~now:(now ()) "scripted.test") in
  let config =
    match Tls.Config.server ~certificates:(`Single ([ cert ], key)) () with
    | Ok c -> c
    | Error (`Msg m) -> Alcotest.fail m
  in
  let connection fd =
    let* ic, oc =
      if tls then
        let+ t = Tls_lwt.Unix.server_of_fd config fd in
        Tls_lwt.of_t t
      else
        Lwt.return
          ( Lwt_io.of_fd ~mode:Lwt_io.Input fd,
            Lwt_io.of_fd ~mode:Lwt_io.Output fd )
    in
    let* () = script.serve ic oc in
    let* () = Lwt_io.flush oc in
    if script.reset then (
      Lwt_unix.setsockopt_optint fd Unix.SO_LINGER (Some 0);
      Lwt_unix.close fd)
    else Lwt_io.close oc
  in
  let rec accept () =
    let* fd, _ = Lwt_unix.accept listener in
    incr connections;
    Lwt.async (fun () ->
        Lwt.catch (fun () -> connection fd) (fun _ -> Lwt.return_unit));
    accept ()
  in
  Lwt.async (fun () -> Lwt.catch accept (fun _ -> Lwt.return_unit));
  let+ _ =
    ok "scripted"
      (Store.create_service env.store ~vault_id:env.vault.id
         (bearer_service ~host:"scripted.test" ~port ~substitutions "scripted"))
  in
  (port, connections)

type agent = {
  ic : Ic.t;
  oc : Lwt_io.output_channel;
  request : string -> string;  (** The start of a request with a method. *)
  hang_up : unit -> unit Lwt.t;
      (** Closes the connection, without a TLS closure alert first. *)
}

(* An agent connected to it through the proxy. *)
let agent ?reset env ~tls ~port =
  let* ((raw_ic, raw_oc) as conn) = connect_proxy ?reset env in
  let hang_up () =
    let* () = Lwt_io.flush raw_oc in
    Lwt_io.close raw_oc
  in
  if tls then
    let+ t = tunnel env ~host:"scripted.test" ~port ~conn () in
    match t with
    | Ok (ic, oc) ->
        let request meth =
          Printf.sprintf "%s /x HTTP/1.1\r\nHost: scripted.test\r\n" meth
        in
        { ic; oc; request; hang_up }
    | Error c -> Alcotest.failf "CONNECT: %d" c
  else
    let request meth =
      Printf.sprintf
        "%s http://scripted.test:%d/x HTTP/1.1\r\nProxy-Authorization: %s\r\n"
        meth port (proxy_auth env)
    in
    Lwt.return { ic = Ic.create raw_ic; oc = raw_oc; request; hang_up }

(* Reads until [enough] of what has come, or until the connection ends. *)
let read_until read ?(enough = fun _ -> false) buf =
  let rec go () =
    if enough (Buffer.contents buf) then Lwt.return_unit
    else
      let* s = Lwt.catch read (fun _ -> Lwt.return "") in
      if s = "" then Lwt.return_unit
      else (
        Buffer.add_string buf s;
        go ())
  in
  go ()

let over_both name f =
  [
    e2e ("TLS: " ^ name) (fun env -> f env ~tls:true);
    e2e ("plain HTTP: " ^ name) (fun env -> f env ~tls:false);
  ]

(* The one row that a request leaves. *)
let the_row env =
  let* _ = logs_until env (fun l -> l <> []) in
  (* A second row would follow at once. *)
  let* () = Lwt_unix.sleep 0.05 in
  let+ l = logs env in
  match l with
  | [ (row : Store.log_entry) ] -> row
  | l -> Alcotest.failf "%d log rows" (List.length l)

(* Sends [s] so that each CR and each LF starts a read of its own: cohttp's
   [read_line] gives [None] for an empty line that its buffer does not hold
   yet, as for the end of the connection. *)
let send_in_pieces oc s =
  let rec go i =
    if i >= String.length s then Lwt.return_unit
    else
      let rec stop j =
        if j < String.length s && s.[j] <> '\r' && s.[j] <> '\n' then
          stop (j + 1)
        else j
      in
      let j = stop (i + 1) in
      let* () = send oc (String.sub s i (j - i)) in
      let* () = Lwt_unix.sleep 0.002 in
      go j
  in
  go 0

let last = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nlast"

(* The upstream answers [response] to the first request, and then [last]. *)
let whole ?(meth = "GET") ?expected ?(closes = false) name response =
  let expected = Option.value expected ~default:response in
  let both write name =
    over_both name (fun env ~tls ->
        let first = ref true in
        let serve ic oc =
          let* _ = Req.read (Ic.create ic) in
          let r = if !first then response else last in
          first := false;
          write oc r
        in
        let* port, _ = scripted env ~tls { serve; reset = false } in
        let* { ic; oc; request; _ } = agent env ~tls ~port in
        let* () = send oc (request meth ^ "\r\n") in
        let got = Buffer.create 256 in
        let expected = if closes then expected else expected ^ last in
        let* () =
          if closes then Lwt.return_unit else send oc (request "GET" ^ "\r\n")
        in
        let* () =
          read_until
            (fun () -> Ic.read ic 4096)
            ~enough:(fun s ->
              (not closes) && String.length s >= String.length expected)
            got
        in
        Alcotest.(check string) "received" expected (Buffer.contents got);
        let requests = if closes then 1 else 2 in
        let+ rows = logs_until env (fun l -> List.length l >= requests) in
        Alcotest.(check (list (option string)))
          "logged errors"
          (List.init requests (fun _ -> None))
          (List.map (fun (row : Store.log_entry) -> row.error) rows))
  in
  both Lwt_io.write name @ both send_in_pieces (name ^ ", in pieces")

(* An upload that comes in pieces arrives whole, streamed or replaced in. *)
let whole_upload ?substitutions name body ~arrives =
  over_both name (fun env ~tls ->
      let got = Buffer.create 256 in
      let serve ic oc =
        let read () = Lwt_io.read ~count:4096 ic in
        let* () =
          read_until read ~enough:(String.ends_with ~suffix:arrives) got
        in
        Lwt_io.write oc last
      in
      let* port, _ =
        scripted env ~tls ?substitutions { serve; reset = false }
      in
      let* { ic; oc; request; _ } = agent env ~tls ~port in
      let* () = send oc (request "PUT") in
      let* () = send_in_pieces oc body in
      let* r = read_response ic in
      Alcotest.(check int) "status" 200 r.status;
      let+ row = the_row env in
      Alcotest.(check (option string)) "logged error" None row.error)

let switching =
  "HTTP/1.1 101 Switching Protocols\r\n\
   Upgrade: websocket\r\n\
   Connection: Upgrade\r\n\
   \r\n"

(* A connection relayed after 101, which the upstream ends with a close or a
   reset: nothing of keystile's own is written into it. *)
let relayed ~reset name =
  over_both name (fun env ~tls ->
      let serve ic oc =
        let ic = Ic.create ic in
        let* _ = Req.read ic in
        let* () = send_in_pieces oc switching in
        let* () = send oc "hello" in
        let* s = Ic.read ic 4 in
        let* () = send oc ("; got " ^ s) in
        (* Until the agent has read it. *)
        let* _ = Ic.read ic 4 in
        Lwt.return_unit
      in
      let* port, _ = scripted env ~tls { serve; reset } in
      let* { ic; oc; request; _ } = agent env ~tls ~port in
      let* () =
        send oc
          (request "GET" ^ "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
      in
      let got = Buffer.create 256 in
      let read () = Ic.read ic 4096 in
      let* () = read_until read ~enough:(contains ~sub:"hello") got in
      let* () = send oc "ping" in
      let* () = read_until read ~enough:(contains ~sub:"got ping") got in
      let* () = send oc "done" in
      let* () = read_until read got in
      Alcotest.(check string)
        "received"
        (switching ^ "hello; got ping")
        (Buffer.contents got);
      let+ row = the_row env in
      Alcotest.(check int) "logged status" 101 row.status)

let whole_tests =
  List.concat
    [
      whole "a response with a length"
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
      whole "an empty response" "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
      whole "HEAD" ~meth:"HEAD"
        "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n";
      whole "204" "HTTP/1.1 204 No Content\r\nX-A: b\r\n\r\n";
      whole "304" "HTTP/1.1 304 Not Modified\r\nContent-Length: 1000\r\n\r\n";
      whole "chunks with a trailer"
        "HTTP/1.1 200 OK\r\n\
         Transfer-Encoding: chunked\r\n\
         \r\n\
         5;a=b\r\n\
         hello\r\n\
         0\r\n\
         X-Sum: 1\r\n\
         \r\n"
        ~expected:
          "HTTP/1.1 200 OK\r\n\
           transfer-encoding: chunked\r\n\
           \r\n\
           5\r\n\
           hello\r\n\
           0\r\n\
           \r\n";
      whole "a response without a length ends with the connection" ~closes:true
        "HTTP/1.1 200 OK\r\nX-A: b\r\n\r\nhello"
        ~expected:"HTTP/1.1 200 OK\r\nX-A: b\r\nconnection: close\r\n\r\nhello";
      whole "informational responses"
        "HTTP/1.1 100 Continue\r\n\
         \r\n\
         HTTP/1.1 103 Early Hints\r\n\
         Link: a\r\n\
         \r\n\
         HTTP/1.1 200 OK\r\n\
         Content-Length: 2\r\n\
         \r\n\
         hi"
        ~expected:"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi";
      whole_upload "an upload in pieces"
        "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Sum: 1\r\n\r\n"
        ~arrives:"\r\n\r\n5\r\nhello\r\n0\r\n\r\n";
      whole_upload "an upload to replace in, in pieces"
        ~substitutions:[ sub ~surfaces:[ Substitution.Body ] () ]
        "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        ~arrives:"\r\n\r\nhello";
      relayed ~reset:false "a connection relayed after 101";
      relayed ~reset:true "a reset after 101 adds no response";
    ]

let part = String.make 900 'a'

(* [keys]: the credentials that may have reached the upstream. *)
let check_row (row : Store.log_entry) ~status ~decision ~keys =
  Alcotest.(check int) "logged status" status row.status;
  Alcotest.(check string) "logged decision" decision row.decision;
  Alcotest.(check (list string)) "logged keys" keys row.credential_keys

let part_seen = contains ~sub:"aaa"

(* The upstream sends [response], and ends the connection once the agent has
   part of the body. *)
let cut_response ~reset name response =
  over_both name (fun env ~tls ->
      let cut, cut_now = Lwt.wait () in
      let serve ic oc =
        let* _ = Req.read (Ic.create ic) in
        let* () = send oc response in
        cut
      in
      let* port, _ = scripted env ~tls { serve; reset } in
      let* { ic; oc; request; _ } = agent env ~tls ~port in
      let* () = send oc (request "GET" ^ "\r\n") in
      let got = Buffer.create 2048 in
      let read () = Ic.read ic 4096 in
      let* () = read_until read ~enough:part_seen got in
      Lwt.wakeup_later cut_now ();
      (* Ends well before the timeouts: the proxy closes the connection. *)
      let* () = read_until read got in
      let got = Buffer.contents got in
      Alcotest.(check bool)
        "the response has started" true
        (String.starts_with ~prefix:"HTTP/1.1 200 OK\r\n" got);
      Alcotest.(check bool)
        "no second response" false
        (contains ~sub:"HTTP/1.1 502" got || contains ~sub:"upstream_error" got);
      Alcotest.(check bool)
        "no last chunk" false
        (contains ~sub:"\r\n0\r\n" got);
      let+ row = the_row env in
      Alcotest.(check int) "logged status" 200 row.status;
      Alcotest.(check (option int))
        "logged upstream status" (Some 200) row.upstream_status;
      Alcotest.(check bool) "logged bytes" true (row.response_bytes > 0);
      Alcotest.(check (option string))
        "logged error" (Some "the response body from upstream ended early")
        row.error)

let check_writing_failed (row : Store.log_entry) =
  Alcotest.(check bool)
    "logged error" true
    (String.starts_with ~prefix:"writing to the agent failed: "
       (Option.value row.error ~default:""))

(* The agent closes the connection while the response is on its way. *)
let agent_leaves =
  over_both "the agent leaves before the end of a response" (fun env ~tls ->
      let serve ic oc =
        let* _ = Req.read (Ic.create ic) in
        let* () = send oc "HTTP/1.1 200 OK\r\nX-A: b\r\n\r\n" in
        (* Until the proxy closes the connection. *)
        let rec go () =
          let* () = send oc part in
          go ()
        in
        go ()
      in
      let* port, _ = scripted env ~tls { serve; reset = false } in
      let* { ic; oc; request; hang_up; _ } = agent env ~tls ~port in
      let* () = send oc (request "GET" ^ "\r\n") in
      let* () =
        read_until
          (fun () -> Ic.read ic 4096)
          ~enough:part_seen (Buffer.create 2048)
      in
      let* () = hang_up () in
      let+ row = the_row env in
      check_row row ~status:200 ~decision:"injected" ~keys:[ "TOKEN" ];
      check_writing_failed row)

(* The agent resets the connection before the upstream answers with 101. *)
let agent_leaves_before_101 =
  over_both "the agent leaves before a 101" (fun env ~tls ->
      let arrived, arrive = Lwt.wait () and left, leave = Lwt.wait () in
      let serve ic oc =
        let ic = Ic.create ic in
        let* _ = Req.read ic in
        Lwt.wakeup_later arrive ();
        let* () = left in
        let* () = send oc switching in
        (* Until the proxy closes the connection. *)
        let+ _ = Ic.read ic 1 in
        ()
      in
      let* port, _ = scripted env ~tls { serve; reset = false } in
      let* { oc; request; hang_up; _ } = agent ~reset:true env ~tls ~port in
      let* () =
        send oc
          (request "GET" ^ "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
      in
      let* () = arrived in
      let* () = hang_up () in
      (* Until the proxy's socket has the reset. *)
      let* () = Lwt_unix.sleep 0.05 in
      Lwt.wakeup_later leave ();
      let+ row = the_row env in
      check_row row ~status:101 ~decision:"injected" ~keys:[ "TOKEN" ];
      Alcotest.(check (option int))
        "logged upstream status" (Some 101) row.upstream_status;
      (* Over TLS the head is still in a buffer when the row is written. *)
      if not tls then check_writing_failed row)

(* The upstream closes before the empty line that ends the head. *)
let cut_head =
  over_both "a head that ends early gives 502" (fun env ~tls ->
      let serve ic oc =
        let* _ = Req.read (Ic.create ic) in
        Lwt_io.write oc "HTTP/1.1 200 OK\r\nContent-Length: 10"
      in
      let* port, _ = scripted env ~tls { serve; reset = false } in
      let* { ic; oc; request; _ } = agent env ~tls ~port in
      let* () = send oc (request "GET" ^ "\r\n") in
      let* r = read_response ic in
      Alcotest.(check int) "status" 502 r.status;
      let+ row = the_row env in
      check_row row ~status:502 ~decision:"error" ~keys:[ "TOKEN" ];
      Alcotest.(check (option string))
        "logged error" (Some "upstream closed the connection") row.error)

(* The agent sends [body], and closes the connection once the upstream has
   part of it. *)
let cut_upload ~reset name body =
  over_both name (fun env ~tls ->
      let got = Buffer.create 2048 in
      let arrived, arrive = Lwt.wait () and ended, finish = Lwt.wait () in
      let serve ic _ =
        let read () = Lwt_io.read ~count:4096 ic in
        let* () = read_until read ~enough:part_seen got in
        Lwt.wakeup_later arrive ();
        let+ () = read_until read got in
        Lwt.wakeup_later finish ()
      in
      let* port, _ = scripted env ~tls { serve; reset = false } in
      let* { oc; request; hang_up; _ } = agent ~reset env ~tls ~port in
      let* () = send oc (request "PUT" ^ body) in
      let* () = arrived in
      let* () = hang_up () in
      let* () = ended in
      Alcotest.(check bool)
        "no last chunk upstream" false
        (contains ~sub:"\r\n0\r\n" (Buffer.contents got));
      let+ row = the_row env in
      check_row row ~status:400 ~decision:"error" ~keys:[ "TOKEN" ];
      Alcotest.(check bool) "logged bytes" true (row.request_bytes > 0);
      Alcotest.(check (option string))
        "logged error" (Some "the request body ended early") row.error)

(* The same, to a service that replaces placeholders in the body. *)
let cut_replaced_upload ~reset name body =
  over_both name (fun env ~tls ->
      let serve _ _ = Lwt.return_unit in
      let* port, connections =
        scripted env ~tls
          ~substitutions:[ sub ~surfaces:[ Substitution.Body ] () ]
          { serve; reset = false }
      in
      let* { oc; request; hang_up; _ } = agent ~reset env ~tls ~port in
      let* () = send oc (request "PUT" ^ body) in
      (* Until the proxy has read the head: a reset drops what it has not. *)
      let* () = Lwt_unix.sleep 0.05 in
      let* () = hang_up () in
      let+ row = the_row env in
      Alcotest.(check int) "connections upstream" 0 !connections;
      check_row row ~status:400 ~decision:"denied" ~keys:[];
      Alcotest.(check (option string))
        "logged error" (Some "the request body ended early") row.error)

let cut_tests =
  let sized = "Content-Length: 1000\r\n\r\n" ^ part in
  let chunked = "Transfer-Encoding: chunked\r\n\r\n" in
  let in_a_chunk = chunked ^ "3e8\r\n" ^ part in
  let between_chunks = chunked ^ "384\r\n" ^ part ^ "\r\n" in
  let ok = "HTTP/1.1 200 OK\r\n" in
  List.concat
    (cut_head :: agent_leaves :: agent_leaves_before_101
    :: cut_response ~reset:true "a response without a length, reset"
         (ok ^ "X-A: b\r\n\r\n" ^ part)
    :: List.concat_map
         (fun (what, message) ->
           [
             cut_response ~reset:false
               ("a response closed " ^ what)
               (ok ^ message);
             cut_response ~reset:true ("a response reset " ^ what) (ok ^ message);
             cut_upload ~reset:false ("an upload closed " ^ what) message;
             cut_upload ~reset:true ("an upload reset " ^ what) message;
             cut_replaced_upload ~reset:false
               ("an upload to replace in, closed " ^ what)
               message;
             cut_replaced_upload ~reset:true
               ("an upload to replace in, reset " ^ what)
               message;
           ])
         [
           ("before its length", sized);
           ("in a chunk", in_a_chunk);
           ("between chunks", between_chunks);
         ])

(* The upstreams whose keys are long enough, and those that are refused. *)
let upstream_tls_tests =
  List.map
    (fun (name, upstream, expected) ->
      e2e ~upstream name (fun env ->
          let* ic, oc = open_tunnel env in
          let* () = send oc "GET /x HTTP/1.1\r\nHost: api.test\r\n\r\n" in
          let* r = read_response ic in
          let+ l = logs_until env (fun l -> l <> []) in
          let log : Store.log_entry = List.hd l in
          match expected with
          | `Accepted ->
              Alcotest.(check int) ("status: " ^ r.body) 200 r.status;
              Alcotest.(check (option string)) "log" None log.error
          | `Refused why ->
              Alcotest.(check int) "status" 502 r.status;
              let says what s =
                if not (contains ~sub:why s) then
                  Alcotest.failf "%s: %S does not say %S" what s why;
                if contains ~sub:"secret-token" s then
                  Alcotest.failf "%s shows the credential: %s" what s
              in
              says "the answer" r.body;
              says "the request log" (Option.value log.error ~default:"")))
    (Tls_peers.cases ~host:"api.test")

(* OAuth credentials: the proxy refreshes an access token that is about to
   expire, at the fake token endpoint, which the upstream's CA signs. *)

module Fake = Fake_token_endpoint
module Refresh = Keystile_proxy.Refresh

let in_s s = Option.get (Ptime.add_span (now ()) (Ptime.Span.of_int_s s))

let token_endpoint env =
  let cert, key = get (Ca.leaf env.upstream_ca ~now:(now ()) "localhost") in
  let tls =
    match Tls.Config.server ~certificates:(`Single ([ cert ], key)) () with
    | Ok c -> c
    | Error (`Msg m) -> Alcotest.fail m
  in
  Fake.start ~tls ~refresh_token:"refresh-0" ()

(* TOKEN, which the service api uses, becomes an OAuth credential. Its
   access token was got [got] ago: an hour by default, so that [expires_at]
   alone says when it is refreshed. *)
let set_oauth ?(got = 3600) env (e : Fake.t) ~expires_at =
  let seal context v = Crypto.seal env.dek ~context v in
  let vault_id = env.vault.id and key = "TOKEN" in
  ok "set oauth"
    (Store.set_oauth_credential ~refreshed_at:(in_s (-got)) env.store ~vault_id
       ~key
       ~ciphertext:(seal (Store.credential_context ~vault_id ~key) "access-0")
       ~client:
         {
           token_url = e.url;
           client_id = "client-1";
           token_auth = `Post;
           scopes = None;
         }
       ~secrets:
         {
           client_secret =
             Some
               (seal
                  (Store.client_secret_context ~vault_id ~key)
                  "the-client-secret");
           refresh_token =
             seal (Store.refresh_token_context ~vault_id ~key) "refresh-0";
         }
       ~expires_at)

let get_api env =
  let* ic, oc = open_tunnel env in
  let* () = send oc "GET /x HTTP/1.1\r\nHost: api.test\r\n\r\n" in
  read_response ic

let bearer r = header "authorization" (json r)

let oauth_state env =
  let+ l =
    ok "list" (Store.list_credentials env.store ~vault_id:env.vault.id)
  in
  let c = List.find (fun (c : Store.credential) -> c.key = "TOKEN") l in
  Option.get c.oauth

let no_secret what s =
  List.iter
    (fun secret ->
      if contains ~sub:secret s then
        Alcotest.failf "%s shows %s: %s" what secret s)
    [ "refresh-0"; "the-client-secret"; "access-0" ]

let oauth_tests =
  [
    e2e "an access token about to expire is refreshed once" (fun env ->
        let* e = token_endpoint env in
        let* () = set_oauth env e ~expires_at:(Some (in_s 60)) in
        let* before =
          ok "list" (Store.list_credentials env.store ~vault_id:env.vault.id)
        in
        let* r = get_api env in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check (option string))
          "new token" (Some "Bearer access-1") (bearer r);
        let* r = get_api env in
        Alcotest.(check (option string))
          "same token" (Some "Bearer access-1") (bearer r);
        Alcotest.(check int) "one refresh" 1 e.issued;
        Alcotest.(check (option string))
          "secret in the form" (Some "the-client-secret")
          (List.assoc_opt "client_secret" (snd (List.hd e.requests)));
        let* r =
          ok "refresh"
            (Store.get_oauth_refresh env.store ~vault_id:env.vault.id
               ~key:"TOKEN")
        in
        let r = Option.get r in
        Alcotest.(check (result string string))
          "rotated" (Ok "refresh-1")
          (Crypto.open_ env.dek
             ~context:
               (Store.refresh_token_context ~vault_id:env.vault.id ~key:"TOKEN")
             r.secrets.refresh_token);
        let+ after =
          ok "list" (Store.list_credentials env.store ~vault_id:env.vault.id)
        in
        Alcotest.(check bool)
          "updated_at stays" true
          (List.map (fun (c : Store.credential) -> c.updated_at) before
          = List.map (fun (c : Store.credential) -> c.updated_at) after));
    e2e "a token that lives 5 minutes or less is refreshed once" (fun env ->
        let* e = token_endpoint env in
        Lwt_list.iter_s
          (fun lifetime ->
            e.expires_in <- Some lifetime;
            e.issued <- 0;
            e.refresh_token <- "refresh-0";
            let* () = set_oauth ~got:0 env e ~expires_at:(Some (in_s (-1))) in
            let+ () =
              Lwt_list.iter_s
                (fun _ ->
                  let+ r = get_api env in
                  Alcotest.(check int) "status" 200 r.status)
                [ 1; 2; 3; 4 ]
            in
            Alcotest.(check int)
              (Printf.sprintf "one refresh for %d s" lifetime)
              1 e.issued)
          [ 300; 120 ]);
    e2e "a fresh token, or one without expiry, is not refreshed" (fun env ->
        let* e = token_endpoint env in
        let* () = set_oauth env e ~expires_at:(Some (in_s 3600)) in
        let* r = get_api env in
        Alcotest.(check (option string))
          "fresh" (Some "Bearer access-0") (bearer r);
        let* () = set_oauth env e ~expires_at:None in
        let+ r = get_api env in
        Alcotest.(check (option string))
          "no expiry" (Some "Bearer access-0") (bearer r);
        Alcotest.(check int) "no refresh" 0 e.issued);
    e2e "requests at once wait for one refresh" (fun env ->
        let* e = token_endpoint env in
        e.delay <- 0.3;
        let* () = set_oauth env e ~expires_at:(Some (in_s (-10))) in
        let+ rs = Lwt_list.map_p (fun _ -> get_api env) (List.init 8 Fun.id) in
        List.iter
          (fun r ->
            Alcotest.(check (option string))
              "token" (Some "Bearer access-1") (bearer r))
          rs;
        Alcotest.(check int) "one refresh" 1 e.issued);
    e2e "a rejected refresh answers 502 and stops" (fun env ->
        let* e = token_endpoint env in
        e.answer <- Echo 400;
        let* () = set_oauth env e ~expires_at:(Some (in_s 60)) in
        let* r = get_api env in
        Alcotest.(check int) "status" 502 r.status;
        Alcotest.(check (option string))
          "error" (Some "credential_refresh_failed")
          (Cohttp.Header.get r.headers "x-keystile-error");
        no_secret "the response" r.body;
        Alcotest.(check bool)
          "names the key" true
          (contains ~sub:"credential TOKEN could not be refreshed" r.body);
        let* r = get_api env in
        Alcotest.(check int) "again" 502 r.status;
        Alcotest.(check int) "asked once" 1 (List.length e.requests);
        let* o = oauth_state env in
        Alcotest.(check bool) "stopped" true o.stopped;
        Alcotest.(check (option string))
          "code" (Some "HTTP 400 invalid_grant") o.last_error;
        let+ logs = logs_until env (fun l -> List.length l >= 2) in
        let l = List.hd logs in
        Alcotest.(check string) "decision" "error" l.decision;
        Alcotest.(check bool) "keys" true (List.mem "TOKEN" l.credential_keys);
        Alcotest.(check (option int)) "no upstream" None l.upstream_status;
        no_secret "the log" (Option.value l.error ~default:""));
    e2e "a failure that may pass keeps a token that lasts" (fun env ->
        let* e = token_endpoint env in
        e.answer <- Error (503, "server_error");
        let* () = set_oauth env e ~expires_at:(Some (in_s 60)) in
        let* r = get_api env in
        Alcotest.(check (option string))
          "old token" (Some "Bearer access-0") (bearer r);
        let* r = get_api env in
        Alcotest.(check int) "still" 200 r.status;
        Alcotest.(check int)
          "not asked again at once" 1 (List.length e.requests);
        let+ o = oauth_state env in
        Alcotest.(check bool) "not stopped" false o.stopped;
        Alcotest.(check (option string))
          "code" (Some "HTTP 503 other") o.last_error);
    e2e "a failure that may pass, with an expired token, answers 502"
      (fun env ->
        let* e = token_endpoint env in
        e.answer <- Error (503, "server_error");
        let* () = set_oauth env e ~expires_at:(Some (in_s (-1))) in
        let* r = get_api env in
        Alcotest.(check int) "status" 502 r.status;
        e.answer <- Tokens;
        let* r = get_api env in
        Alcotest.(check int) "paused" 502 r.status;
        let+ o = oauth_state env in
        Alcotest.(check bool) "not stopped" false o.stopped);
  ]

(* Two servers on one database: Refresh.ensure on two stores at once, with
   a rotating endpoint. One refresh; every request gets a usable token. *)
let two_servers =
  [
    e2e "two servers refresh once" (fun env ->
        let* e = token_endpoint env in
        e.delay <- 0.3;
        let* () = set_oauth env e ~expires_at:(Some (in_s 30)) in
        Test_db.with_second_store env.store @@ fun other ->
        let r store =
          { Refresh.store; dek = env.dek; http = env.cfg.oauth; now }
        in
        let* results =
          Lwt_list.map_p
            (fun store ->
              Refresh.ensure (r store) ~vault_id:env.vault.id ~key:"TOKEN")
            (List.concat (List.init 5 (fun _ -> [ env.store; other ])))
        in
        List.iter
          (fun x -> Alcotest.(check bool) "usable" true (Result.is_ok x))
          results;
        Alcotest.(check int) "one refresh" 1 e.issued;
        let+ r = get_api env in
        Alcotest.(check (option string))
          "refreshed" (Some "Bearer access-1") (bearer r));
    Alcotest_lwt.test_case_sync "a lease outlasts a request to the endpoint"
      `Quick (fun () ->
        Alcotest.(check bool)
          "three times the timeout" true
          (Refresh.lease >= 3. *. Keystile_oauth.Oauth.timeout));
    e2e "an expiry beyond what time holds is no expiry" (fun env ->
        let* e = token_endpoint env in
        e.expires_in <- Some max_int;
        let* () = set_oauth env e ~expires_at:(Some (in_s 60)) in
        let* r = get_api env in
        Alcotest.(check (option string))
          "refreshed" (Some "Bearer access-1") (bearer r);
        let+ o = oauth_state env in
        Alcotest.(check bool) "no expiry" true (o.expires_at = None));
    e2e "a refresh token of another address is not sent" (fun env ->
        let* e = token_endpoint env in
        let* () = set_oauth env e ~expires_at:(Some (in_s 60)) in
        let r =
          {
            Refresh.store = env.store;
            dek = env.dek;
            http =
              Proxy.oauth_http ~authenticator:env.cfg.upstream_authenticator
                ~allow_private:[];
            now;
          }
        in
        let* x = Refresh.ensure r ~vault_id:env.vault.id ~key:"TOKEN" in
        Alcotest.(check bool) "failed" true (x = Error Refresh.Failed);
        Alcotest.(check int) "nothing sent" 0 (List.length e.requests);
        let+ o = oauth_state env in
        Alcotest.(check (option string))
          "code" (Some "forbidden_address") o.last_error);
  ]

(* Control characters in the method, the target or a header: the request is
   refused before it reaches the upstream, which might read a bare LF as the
   end of a line. *)

let has_control s =
  String.exists (fun c -> Char.code c < 0x20 || Char.code c = 0x7f) s

let refused_before_upstream env what r =
  Alcotest.(check int) (what ^ ": status") 400 r.status;
  Alcotest.(check (option string))
    (what ^ ": code") (Some "bad_request")
    (Cohttp.Header.get r.headers "x-keystile-error");
  Alcotest.(check int)
    (what ^ ": upstream connections")
    0
    !(env.upstream_connections);
  let+ l = logs_until env (fun l -> l <> []) in
  match l with
  | [ (l : Store.log_entry) ] ->
      Alcotest.(check string) (what ^ ": decision") "denied" l.decision;
      Alcotest.(check bool)
        (what ^ ": the log has no control character")
        false
        (has_control l.meth || has_control l.path
        || has_control (Option.value ~default:"" l.error))
  | l -> Alcotest.failf "%s: %d log entries" what (List.length l)

let in_tunnel what request =
  e2e what (fun env ->
      let* ic, oc = open_tunnel env in
      let* () = send oc request in
      let* r = read_response ic in
      refused_before_upstream env what r)

let plain what request =
  e2e what (fun env ->
      let* ic, oc = connect_proxy env in
      let* () = send oc (request env) in
      let* r = read_response (Ic.create ic) in
      refused_before_upstream env what r)

let control_tests =
  [
    in_tunnel "a method with a tab and a line feed"
      "DELETE\t/admin\tHTTP/1.1\nX:\tGET /x HTTP/1.1\r\nHost: api.test\r\n\r\n";
    in_tunnel "a target with a tab and a line feed"
      "GET /x\tHTTP/1.1\n\
       X-A:\ta\n\n\
       DELETE\t/admin\tHTTP/1.1\n\
       X-Pad: HTTP/1.1\r\n\
       Host: api.test\r\n\
       \r\n";
    in_tunnel "a query with a line feed"
      "GET /x?a=1\nX-A:\tb HTTP/1.1\r\nHost: api.test\r\n\r\n";
    in_tunnel "a header value with a line feed"
      "POST /x HTTP/1.1\r\n\
       Host: api.test\r\n\
       X-B: a\n\
       Content-Length: 1\n\n\
       Z\r\n\
       Content-Length: 4\r\n\
       \r\n\
       AAAA";
    in_tunnel "a header value with NUL"
      "GET /x HTTP/1.1\r\nHost: api.test\r\nX-B: a\000b\r\n\r\n";
    in_tunnel "a header value with DEL"
      "GET /x HTTP/1.1\r\nHost: api.test\r\nX-B: a\127b\r\n\r\n";
    plain "plain HTTP: a target with a tab and a line feed" (fun env ->
        Printf.sprintf
          "GET http://plain.test:%d/x\tHTTP/1.1\n\
           X-A:\ta\n\n\
           DELETE\t/admin\tHTTP/1.1\n\
           X-Pad: HTTP/1.1\r\n\
           Proxy-Authorization: %s\r\n\
           \r\n"
          env.plain_port (proxy_auth env));
    plain "plain HTTP: a method with a tab and a line feed" (fun env ->
        Printf.sprintf
          "DELETE\t/admin\tHTTP/1.1\n\
           X:\tGET http://plain.test:%d/x HTTP/1.1\r\n\
           Proxy-Authorization: %s\r\n\
           \r\n"
          env.plain_port (proxy_auth env));
    plain "plain HTTP: a header value with a line feed" (fun env ->
        Printf.sprintf
          "GET http://plain.test:%d/x HTTP/1.1\r\n\
           Proxy-Authorization: %s\r\n\
           X-B: a\n\
           X-C: b\r\n\
           \r\n"
          env.plain_port (proxy_auth env));
    (* Not a control character, but refused before the upstream too: Tomcat
       removes ;... from a segment before it resolves .. *)
    in_tunnel "a .. segment with path parameters"
      "GET /x/..;/admin HTTP/1.1\r\nHost: api.test\r\n\r\n";
    plain "plain HTTP: a .. segment with path parameters" (fun env ->
        Printf.sprintf
          "GET http://plain.test:%d/x/..;foo/admin HTTP/1.1\r\n\
           Proxy-Authorization: %s\r\n\
           \r\n"
          env.plain_port (proxy_auth env));
    (* Not a control character either: some servers read \ as /. *)
    in_tunnel "a backslash in the path"
      "GET /x\\..\\admin HTTP/1.1\r\nHost: api.test\r\n\r\n";
    plain "plain HTTP: a backslash in the path" (fun env ->
        Printf.sprintf
          "GET http://plain.test:%d/x\\..\\admin HTTP/1.1\r\n\
           Proxy-Authorization: %s\r\n\
           \r\n"
          env.plain_port (proxy_auth env));
    in_tunnel "a .. segment before an encoded slash"
      "GET /x/..%2Fadmin HTTP/1.1\r\nHost: api.test\r\n\r\n";
    plain "plain HTTP: a .. segment before an encoded slash" (fun env ->
        Printf.sprintf
          "GET http://plain.test:%d/x/..%%2Fadmin HTTP/1.1\r\n\
           Proxy-Authorization: %s\r\n\
           \r\n"
          env.plain_port (proxy_auth env));
    in_tunnel "a # in the path" "GET /x/..# HTTP/1.1\r\nHost: api.test\r\n\r\n";
    e2e "tabs and other bytes in header values are forwarded" (fun env ->
        let* ic, oc = open_tunnel env in
        let* () =
          send oc
            "PATCH /x%5C?a=1&b=%0A HTTP/1.1\r\n\
             Host: api.test\r\n\
             X-Tab: a\tb\r\n\
             X-Text: caf\xc3\xa9\r\n\
             \r\n"
        in
        let+ r = read_response ic in
        Alcotest.(check int) "status" 200 r.status;
        Alcotest.(check string) "method" "PATCH" (member "method" (json r));
        Alcotest.(check string)
          "resource" "/x%5C?a=1&b=%0A"
          (member "resource" (json r));
        Alcotest.(check (option string))
          "tab" (Some "a\tb")
          (header "x-tab" (json r));
        Alcotest.(check (option string))
          "text" (Some "caf\xc3\xa9")
          (header "x-text" (json r)));
  ]

let () =
  Lwt_main.run
    (Alcotest_lwt.run "keystile.proxy"
       [
         ("proxy auth", auth_tests);
         ("target", target_tests);
         ("address", address_tests);
         ("allowed addresses", allowed_tests);
         ("rewrite", rewrite_tests);
         ("end to end", e2e_tests);
         ("agent tokens", agent_token_tests);
         ("http", http_tests);
         ("control characters", control_tests);
         ("whole transfers", whole_tests);
         ("cut off transfers", cut_tests);
         ("upstream TLS", upstream_tls_tests);
         ("OAuth", oauth_tests);
         ("OAuth on two servers", two_servers);
       ])
