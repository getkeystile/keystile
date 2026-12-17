(* Calls to the Web API from the command line. *)

module Ic = Cohttp_lwt_unix.Private.Input_channel
module Req = Cohttp_lwt_unix.Request
module Resp = Cohttp_lwt_unix.Response
module Client_tls = Keystile_http_client.Client_tls

(* A URL for messages: a user name or password in it may be a secret. *)
let without_userinfo url =
  Uri.to_string (Uri.with_userinfo (Uri.of_string url) None)

(* Without a scheme, a URL's user name and password are not parsed as such,
   so the value is not shown at all. *)
let http_url url =
  match Uri.scheme (Uri.of_string url) with
  | Some ("http" | "https") -> true
  | _ -> false

let answer meth path status body =
  if status >= 200 && status < 300 then Ok body
  else
    (* The API's errors are {"error": code, "message": ...}. *)
    let field k =
      match Yojson.Safe.from_string body with
      | `Assoc _ as j -> (
          match Yojson.Safe.Util.member k j with
          | `String v -> Some v
          | _ -> None)
      | _ | (exception _) -> None
    in
    let message = Option.value (field "message") ~default:body in
    Error
      (Output.failure ~status
         (Option.value (field "error") ~default:"failed")
         (Printf.sprintf "%s %s: %d %s"
            (Cohttp.Code.string_of_method meth)
            path status message))

(* Why ocaml-tls refused a certificate, in a few words: its own message
   prints the whole certificate. The chain's own errors (an expired
   intermediate, no trust anchor) reach here as `InvalidChain. *)
let authentication_failure = function
  | `LeafCertificateExpired _ -> "certificate expired"
  | `LeafInvalidName (_, Some name) ->
      "the certificate does not name " ^ Domain_name.to_string name
  | `LeafInvalidIP (_, Some ip) ->
      "the certificate does not name " ^ Ipaddr.to_string ip
  | `LeafInvalidName (_, None) | `LeafInvalidIP (_, None) ->
      "the certificate does not name the host"
  | `InvalidChain | `EmptyCertificateChain -> "invalid certificate chain"
  | `Msg m -> m
  | _ -> "invalid certificate"

let unreachable endpoint e =
  Output.failure "unreachable"
    (Printf.sprintf "cannot reach %s: %s"
       (without_userinfo endpoint)
       (match e with
       | Unix.Unix_error (e, _, _) -> Unix.error_message e
       | Tls_lwt.Tls_failure (`Error (`AuthenticationFailure v)) ->
           "authentication failure: " ^ authentication_failure v
       | Tls_lwt.Tls_failure f -> Tls.Engine.string_of_failure f
       | Tls_lwt.Tls_alert a -> Client_tls.alert_message a
       | Failure m -> m
       | e -> Printexc.to_string e))

(* What TLS checks the Web API's certificate against: an IP address, or a
   host name. A host that is neither, such as api.123 (a last label of digits
   only), could be checked only by the chain of its certificate, so it fails
   before connecting, as the proxy refuses such an upstream host. *)
let tls_peer host =
  match Ipaddr.of_string host with
  | Ok ip -> `Ip ip
  | Error _ -> (
      match Result.bind (Domain_name.of_string host) Domain_name.host with
      | Ok name -> `Name name
      | Error _ -> failwith (host ^ " is not a host name that TLS can verify"))

(* A connection to the first address of [host] that answers. *)
let connect_any host port =
  let open Lwt.Syntax in
  let* addrs =
    Lwt_unix.getaddrinfo host (string_of_int port)
      [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
  in
  let rec go last = function
    | [] -> (
        match last with
        | Some e -> Lwt.reraise e
        | None -> failwith ("cannot resolve " ^ host))
    | a :: rest ->
        let fd =
          Lwt_unix.socket ~cloexec:true
            (Unix.domain_of_sockaddr a.Unix.ai_addr)
            Unix.SOCK_STREAM 0
        in
        Lwt.catch
          (fun () ->
            let+ () = Lwt_unix.connect fd a.Unix.ai_addr in
            fd)
          (fun e ->
            let* () =
              Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit)
            in
            go (Some e) rest)
  in
  go None addrs

(* The whole body of [resp]. *)
let read_body ic resp =
  let reader = Resp.make_body_reader resp ic in
  let buf = Buffer.create 4096 in
  let rec go () =
    let open Lwt.Syntax in
    let* chunk = Resp.read_body_chunk reader in
    match chunk with
    | Cohttp.Transfer.Chunk s ->
        Buffer.add_string buf s;
        go ()
    | Final_chunk s ->
        Buffer.add_string buf s;
        Lwt.return (Buffer.contents buf)
    | Done -> Lwt.return (Buffer.contents buf)
  in
  go ()

(* A call over HTTP, or over HTTPS with ocaml-tls and the certificates that
   [authenticator ()] trusts; the same TLS as the proxy's (ADR 007, ADR 019). *)
let request ~authenticator ~endpoint ~token meth path body =
  if not (http_url endpoint) then
    Lwt.return
      (Error (Output.input_error "usage" "--endpoint is not an http(s) URL"))
  else
    let open Lwt.Syntax in
    let uri = Uri.of_string (endpoint ^ path) in
    let https = Uri.scheme uri = Some "https" in
    let host = Uri.host_with_default ~default:"localhost" uri in
    let port =
      Option.value (Uri.port uri) ~default:(if https then 443 else 80)
    in
    Lwt.catch
      (fun () ->
        (* Checked before connecting: a host that TLS cannot verify, or no
           trust, fails without a connection. *)
        let tls =
          if not https then None
          else
            let peer = tls_peer host in
            match authenticator () with
            | Error m -> failwith m
            | Ok authenticator -> (
                match
                  Client_tls.config ~authenticator
                    ~alpn_protocols:[ "http/1.1" ] ()
                with
                | Ok config -> Some (config, peer)
                | Error (`Msg m) -> failwith m)
        in
        let* fd = connect_any host port in
        let* ic, oc =
          Lwt.catch
            (fun () ->
              match tls with
              | None ->
                  Lwt.return
                    ( Lwt_io.of_fd ~mode:Lwt_io.Input fd,
                      Lwt_io.of_fd ~mode:Lwt_io.Output fd )
              | Some (config, `Name name) ->
                  let+ t = Tls_lwt.Unix.client_of_fd config ~host:name fd in
                  Tls_lwt.of_t t
              | Some (config, `Ip ip) ->
                  let+ t = Tls_lwt.Unix.client_of_fd config ~ip fd in
                  Tls_lwt.of_t t)
            (fun e ->
              let* () =
                Lwt.catch
                  (fun () -> Lwt_unix.close fd)
                  (fun _ -> Lwt.return_unit)
              in
              Lwt.reraise e)
        in
        Lwt.finalize
          (fun () ->
            let body = Option.value body ~default:"" in
            (* cohttp writes an IPv6 address in Host without the brackets
               that RFC 9110 asks for. *)
            let host_header =
              match Ipaddr.of_string host with
              | Ok (Ipaddr.V6 _) ->
                  let port =
                    match Uri.port uri with
                    | Some p -> ":" ^ string_of_int p
                    | None -> ""
                  in
                  [ ("host", "[" ^ host ^ "]" ^ port) ]
              | _ -> []
            in
            let headers =
              Cohttp.Header.of_list
                (host_header
                @ [
                    ("authorization", "Bearer " ^ token);
                    ("content-type", "application/json");
                    ("connection", "close");
                  ])
            in
            let req =
              Cohttp.Request.make ~meth ~headers
                ~encoding:(Fixed (Int64.of_int (String.length body)))
                uri
            in
            let* () =
              Req.write ~flush:true
                (fun writer -> Req.write_body writer body)
                req oc
            in
            let ic = Ic.create ic in
            let* resp = Resp.read ic in
            match resp with
            | `Ok resp ->
                let+ body = read_body ic resp in
                let status =
                  Cohttp.Code.code_of_status (Cohttp.Response.status resp)
                in
                answer meth path status body
            | `Eof -> failwith "the connection closed without an answer"
            | `Invalid m -> failwith ("an invalid answer: " ^ m))
          (fun () ->
            Lwt.catch (fun () -> Lwt_io.close oc) (fun _ -> Lwt.return_unit)))
      (fun e -> Lwt.return (Error (unreachable endpoint e)))

(* The system's trust: SSL_CERT_FILE, else NIX_SSL_CERT_FILE, else the
   system's store (the keychains on macOS), as ca-certs reads them. *)
let system_authenticator () =
  (* ca-certs takes an empty value for a path, and OCaml cannot unset it to
     fall back to the next variable. *)
  match
    (Sys.getenv_opt "SSL_CERT_FILE", Sys.getenv_opt "NIX_SSL_CERT_FILE")
  with
  | Some "", _ -> Error "SSL_CERT_FILE is empty: unset it or name a file"
  | None, Some "" -> Error "NIX_SSL_CERT_FILE is empty: unset it or name a file"
  | _ -> (
      match Ca_certs.authenticator () with
      | Ok a -> Ok a
      | Error (`Msg m) ->
          (* Its message goes on to ask for a report to ca-certs. *)
          let first =
            match String.split_on_char '\n' m with l :: _ -> l | [] -> m
          in
          Error ("cannot read the trust: " ^ first))

let call ~endpoint ~token meth path body =
  request ~authenticator:system_authenticator ~endpoint ~token meth path body

(* A call that trusts the certificates in [ca_file] rather than SSL_CERT_FILE,
   which keystile run points at keystile's CA (ADR 018). *)
let call_trusting ~ca_file ~endpoint ~token meth path body =
  let authenticator () =
    match
      X509.Certificate.decode_pem_multiple
        (In_channel.with_open_bin ca_file In_channel.input_all)
    with
    | Ok (_ :: _ as cas) ->
        Ok
          (X509.Authenticator.chain_of_trust
             ~time:(fun () -> Some (Ptime_clock.now ()))
             cas)
    | Ok [] | Error _ -> Error ("no certificates in " ^ ca_file)
    | exception Sys_error m -> Error m
  in
  request ~authenticator ~endpoint ~token meth path body
