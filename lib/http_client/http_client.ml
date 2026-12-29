open Lwt.Syntax
module Ic = Cohttp_lwt_unix.Private.Input_channel
module Resp = Cohttp_lwt_unix.Response

exception Forbidden_address of string
exception Tls_failed of string

let () =
  Printexc.register_printer (function Tls_failed m -> Some m | _ -> None)

let ca_authenticator path =
  match In_channel.with_open_bin path In_channel.input_all with
  | exception Sys_error m -> Error m
  | pem -> (
      match X509.Certificate.decode_pem_multiple pem with
      | Ok [] -> Error (path ^ ": no certificate")
      | Ok certs ->
          Ok
            (X509.Authenticator.chain_of_trust
               ~time:(fun () -> Some (Ptime_clock.now ()))
               certs)
      | Error (`Msg m) -> Error (path ^ ": " ^ m))

let form_encode s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' ->
          Buffer.add_char b c
      | c -> Buffer.add_string b (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents b

let form params =
  String.concat "&"
    (List.map (fun (k, v) -> form_encode k ^ "=" ^ form_encode v) params)

let read_body ic resp ~max_body =
  let reader = Resp.make_body_reader resp ic in
  let buf = Buffer.create 4096 in
  let rec go () =
    let* chunk = Resp.read_body_chunk reader in
    match chunk with
    | Cohttp.Transfer.Chunk s | Cohttp.Transfer.Final_chunk s ->
        Buffer.add_string buf s;
        if Buffer.length buf > max_body then
          Lwt.fail_with "the response is too large"
        else if match chunk with Final_chunk _ -> true | _ -> false then
          Lwt.return (Buffer.contents buf)
        else go ()
    | Cohttp.Transfer.Done -> Lwt.return (Buffer.contents buf)
  in
  go ()

type counter = { mutable read : int; mutable limit : int; mutable whole : bool }

let limited counter ic =
  Lwt_io.make ~mode:Lwt_io.Input (fun dst off len ->
      let b = Bytes.create len in
      let* n = Lwt_io.read_into ic b 0 len in
      counter.read <- counter.read + n;
      if counter.read > counter.limit then
        Lwt.fail_with "the response is too large"
      else if n = 0 && counter.whole then Lwt.fail End_of_file
      else (
        Lwt_bytes.blit_from_bytes b 0 dst off n;
        Lwt.return n))

(* What a response may have before its body: the status line and the
   headers. *)
let max_head = 16 * 1024

let ip_of_sockaddr = function
  | Unix.ADDR_INET (a, _) -> Some (Ipaddr_unix.of_inet_addr a)
  | Unix.ADDR_UNIX _ -> None

let connect ~authenticator ~allow_address uri =
  let host = Option.value (Uri.host uri) ~default:"" in
  let https = Uri.scheme uri = Some "https" in
  let port = Option.value (Uri.port uri) ~default:(if https then 443 else 80) in
  let ip = Result.to_option (Ipaddr.of_string host) in
  let peer_name =
    match ip with
    | Some _ -> None
    | None ->
        Result.to_option
          (Result.bind (Domain_name.of_string host) Domain_name.host)
  in
  (* TLS checks the certificate against the name or the address: without
     either, it would check neither. *)
  if https && ip = None && peer_name = None then
    Lwt.fail_with (host ^ " is not a host name")
  else
    let* addrs =
      Lwt_unix.getaddrinfo host (string_of_int port)
        [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
    in
    let allowed =
      List.filter
        (fun (ai : Unix.addr_info) ->
          match ip_of_sockaddr ai.ai_addr with
          | Some a -> allow_address a
          | None -> false)
        addrs
    in
    (* Each address in turn: localhost may be ::1 first, and the provider may
       listen only on 127.0.0.1. *)
    let rec connect_any = function
      | [] -> Lwt.fail_with ("cannot resolve " ^ host)
      | (ai : Unix.addr_info) :: rest ->
          let fd = Lwt_unix.socket ai.ai_family Unix.SOCK_STREAM 0 in
          Lwt.catch
            (fun () ->
              let+ () = Lwt_unix.connect fd ai.ai_addr in
              fd)
            (fun e ->
              let* () =
                Lwt.catch
                  (fun () -> Lwt_unix.close fd)
                  (fun _ -> Lwt.return_unit)
              in
              if rest = [] then Lwt.fail e else connect_any rest)
    in
    let* fd =
      match (addrs, allowed) with
      | _ :: _, [] ->
          Lwt.fail
            (Forbidden_address
               (host ^ " resolves to an address that is not allowed"))
      | _ -> connect_any allowed
    in
    Lwt.catch
      (fun () ->
        if not https then
          Lwt.return
            ( Lwt_io.of_fd ~mode:Lwt_io.Input fd,
              Lwt_io.of_fd ~mode:Lwt_io.Output fd )
        else
          match
            Client_tls.config ~authenticator ?peer_name ?ip
              ~alpn_protocols:[ "http/1.1" ] ()
          with
          | Error (`Msg m) -> Lwt.fail_with m
          | Ok config ->
              let+ t = Client_tls.handshake config ?host:peer_name ?ip fd in
              Tls_lwt.of_t t)
      (fun e ->
        let* () =
          Lwt.catch (fun () -> Lwt_unix.close fd) (fun _ -> Lwt.return_unit)
        in
        match Client_tls.failure e with
        | Some m ->
            Lwt.fail
              (Tls_failed (Printf.sprintf "TLS with %s failed: %s" host m))
        | None -> Lwt.fail e)

let exchange ~authenticator ~allow_address ~max_body meth uri ~headers body =
  match Uri.scheme uri with
  | Some ("http" | "https") ->
      let* ic, oc = connect ~authenticator ~allow_address uri in
      Lwt.finalize
        (fun () ->
          let host =
            match (Uri.host uri, Uri.port uri) with
            | Some h, Some p -> Printf.sprintf "%s:%d" h p
            | Some h, None -> h
            | None, _ -> ""
          in
          let target = Uri.path_and_query uri in
          let target = if target = "" then "/" else target in
          let head =
            [
              ("Host", host);
              ("User-Agent", "keystile");
              ("Accept", "application/json");
              ("Connection", "close");
            ]
            @ headers
            @
            match body with
            | None -> []
            | Some b ->
                [
                  ("Content-Type", "application/x-www-form-urlencoded");
                  ("Content-Length", string_of_int (String.length b));
                ]
          in
          let buf = Buffer.create 512 in
          Buffer.add_string buf
            (Printf.sprintf "%s %s HTTP/1.1\r\n" meth target);
          List.iter
            (fun (k, v) ->
              Buffer.add_string buf (Printf.sprintf "%s: %s\r\n" k v))
            head;
          Buffer.add_string buf "\r\n";
          Option.iter (Buffer.add_string buf) body;
          let* () = Lwt_io.write oc (Buffer.contents buf) in
          let* () = Lwt_io.flush oc in
          (* The status line and the headers have no limit of their own in
             cohttp: the whole response, head and body, is limited. *)
          let ic =
            Ic.create
              (limited
                 { read = 0; limit = max_body + max_head; whole = false }
                 ic)
          in
          let* resp = Resp.read ic in
          match resp with
          | `Ok resp ->
              let+ body = read_body ic resp ~max_body in
              (Cohttp.Code.code_of_status (Resp.status resp), body)
          | `Eof -> Lwt.fail_with "the connection closed"
          | `Invalid m -> Lwt.fail_with ("invalid response: " ^ m))
        (fun () ->
          Lwt.catch (fun () -> Lwt_io.close oc) (fun _ -> Lwt.return_unit))
  | _ -> Lwt.fail_with (Uri.to_string uri ^ " is not HTTP")

let request ?(timeout = 10.) ?(max_body = 1024 * 1024)
    ?(allow_address = fun _ -> true) ~authenticator ~headers meth uri body =
  Lwt_unix.with_timeout timeout (fun () ->
      exchange ~authenticator ~allow_address ~max_body meth uri ~headers body)
