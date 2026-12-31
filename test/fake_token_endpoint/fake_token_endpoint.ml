(* An OAuth token endpoint for the tests, over TLS on a loopback port. It
   accepts only the refresh token that it gave last, so that a credential that
   loses a rotated token fails as it would at a real provider. *)

open Lwt.Syntax

type answer =
  | Tokens  (** A new access token. *)
  | Error of int * string  (** This status and this [error] code. *)
  | Echo of int
      (** This status, with the request's form, secrets and all, in
          [error_description]: an endpoint that echoes. *)
  | Raw of int * string  (** This status and this body. *)
  | Endless_headers  (** A status line, then headers without end. *)
  | Endless_status  (** A status line without end. *)

type t = {
  url : string;
  mutable answer : answer;
  mutable rotate : bool;
  mutable delay : float;
  mutable before : unit -> unit Lwt.t;
  mutable expires_in : int option;
  mutable refresh_token : string;
  mutable issued : int;
  mutable code : (string * string) option;
  mutable requests : ((string * string) list * (string * string) list) list;
}

let json j = Yojson.Safe.to_string j

let answer t params =
  let p k = List.assoc_opt k params in
  let fail status e = (status, json (`Assoc [ ("error", `String e) ])) in
  match t.answer with
  | Raw (status, body) -> (status, body)
  | Endless_headers | Endless_status -> (500, "")
  | Error (status, e) -> fail status e
  | Echo status ->
      ( status,
        json
          (`Assoc
             [
               ("error", `String "invalid_grant");
               ( "error_description",
                 `String
                   (String.concat "&"
                      (List.map (fun (k, v) -> k ^ "=" ^ v) params)) );
             ]) )
  | Tokens ->
      let pkce v =
        Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
          Digestif.SHA256.(to_raw_string (digest_string v))
      in
      let granted =
        match (p "grant_type", t.code) with
        | Some "refresh_token", _ -> p "refresh_token" = Some t.refresh_token
        | Some "authorization_code", Some (code, challenge) ->
            (* A code works once, with the verifier of its challenge. *)
            t.code <- None;
            p "code" = Some code
            && Option.map pkce (p "code_verifier") = Some challenge
        | Some "authorization_code", None -> false
        | _ -> false
      in
      if
        not
          (List.mem (p "grant_type")
             [ Some "refresh_token"; Some "authorization_code" ])
      then fail 400 "unsupported_grant_type"
      else if not granted then fail 400 "invalid_grant"
      else (
        t.issued <- t.issued + 1;
        let access = Printf.sprintf "access-%d" t.issued in
        let refresh =
          if t.rotate then (
            t.refresh_token <- Printf.sprintf "refresh-%d" t.issued;
            [ ("refresh_token", `String t.refresh_token) ])
          else []
        in
        let expires =
          match t.expires_in with
          | Some n -> [ ("expires_in", `Int n) ]
          | None -> []
        in
        ( 200,
          json
            (`Assoc
               ([
                  ("access_token", `String access);
                  ("token_type", `String "Bearer");
                ]
               @ refresh @ expires)) ))

let parse_form body =
  List.map
    (fun (k, v) -> (k, String.concat "," v))
    (Uri.query (Uri.of_string ("?" ^ body)))

let respond oc (status, body) =
  let* () =
    Lwt_io.write oc
      (Printf.sprintf
         "HTTP/1.1 %d X\r\n\
          Content-Type: application/json\r\n\
          Content-Length: %d\r\n\
          Connection: close\r\n\
          \r\n\
          %s"
         status (String.length body) body)
  in
  Lwt_io.flush oc

let serve t ic oc =
  let* line = Lwt_io.read_line ic in
  let rec headers acc =
    let* l = Lwt_io.read_line ic in
    let l = String.trim l in
    if l = "" then Lwt.return acc
    else
      match String.index_opt l ':' with
      | Some i ->
          headers
            (( String.lowercase_ascii (String.sub l 0 i),
               String.trim (String.sub l (i + 1) (String.length l - i - 1)) )
            :: acc)
      | None -> headers acc
  in
  let* hs = headers [] in
  let* body =
    match List.assoc_opt "content-length" hs with
    | Some n -> Lwt_io.read ~count:(int_of_string n) ic
    | None -> Lwt.return ""
  in
  match String.split_on_char ' ' line with
  | [ "POST"; "/token"; _ ] -> (
      let params = parse_form body in
      t.requests <- (hs, params) :: t.requests;
      let* () =
        if t.delay > 0. then Lwt_unix.sleep t.delay else Lwt.return_unit
      in
      let* () = t.before () in
      let rec forever s =
        let* () = Lwt_io.write oc s in
        forever s
      in
      match t.answer with
      | Endless_headers ->
          let* () = Lwt_io.write oc "HTTP/1.1 200 OK\r\n" in
          forever "X-Padding: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n"
      | Endless_status ->
          let* () = Lwt_io.write oc "HTTP/1.1 200 " in
          forever
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      | _ -> respond oc (answer t params))
  | _ -> respond oc (404, "{}")

let start ~tls ~refresh_token () =
  let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Lwt_unix.setsockopt fd Unix.SO_REUSEADDR true;
  let* () = Lwt_unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, 0)) in
  Lwt_unix.listen fd 16;
  let port =
    match Lwt_unix.getsockname fd with
    | Unix.ADDR_INET (_, p) -> p
    | Unix.ADDR_UNIX _ -> assert false
  in
  let t =
    {
      url = Printf.sprintf "https://localhost:%d/token" port;
      answer = Tokens;
      rotate = true;
      delay = 0.;
      before = Lwt.return;
      expires_in = Some 3600;
      refresh_token;
      issued = 0;
      code = None;
      requests = [];
    }
  in
  let rec loop () =
    let* client, _ = Lwt_unix.accept fd in
    Lwt.async (fun () ->
        Lwt.catch
          (fun () ->
            let* s = Tls_lwt.Unix.server_of_fd tls client in
            let ic, oc = Tls_lwt.of_t s in
            let* () = serve t ic oc in
            Lwt_io.close oc)
          (fun _ ->
            Lwt.catch
              (fun () -> Lwt_unix.close client)
              (fun _ -> Lwt.return_unit)));
    loop ()
  in
  Lwt.async loop;
  Lwt.return t
