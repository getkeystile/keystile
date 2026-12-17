(* An OpenID Connect provider for the tests, on a loopback port: it serves
   discovery and its key, "logs in" whoever {!authorize} names, and its token
   endpoint gives an RS256 ID token only for the code it issued, with the
   verifier of the challenge and the same redirect URI. *)

open Lwt.Syntax
module Crypto = Keystile_crypto.Crypto
module Rsa = Mirage_crypto_pk.Rsa

type grant = {
  client_id : string;
  redirect_uri : string;
  challenge : string;
  nonce : string;
  subject : string;
  auth_time : int option;
  email : string option;
  claims : (string * Yojson.Safe.t) list;
}

type t = {
  issuer : string;
  key : Rsa.priv;
  grants : (string, grant) Hashtbl.t;
  mutable token_requests : (string * string) list list;
}

let b64 = Crypto.base64url
let json j = Yojson.Safe.to_string j
let z = Mirage_crypto_pk.Z_extra.to_octets_be

let id_token t (g : grant) =
  let now = int_of_float (Ptime.to_float_s (Ptime_clock.now ())) in
  let header = `Assoc [ ("alg", `String "RS256"); ("kid", `String "k1") ] in
  let payload =
    `Assoc
      ([
         ("iss", `String t.issuer);
         ("sub", `String g.subject);
         ("aud", `String g.client_id);
         ("exp", `Int (now + 300));
         ("iat", `Int now);
         ("nonce", `String g.nonce);
       ]
      @ (match g.email with Some e -> [ ("email", `String e) ] | None -> [])
      @ (match g.auth_time with
        | Some at -> [ ("auth_time", `Int at) ]
        | None -> [])
      @ g.claims)
  in
  let input = b64 (json header) ^ "." ^ b64 (json payload) in
  input ^ "." ^ b64 (Rsa.PKCS1.sign ~hash:`SHA256 ~key:t.key (`Message input))

let discovery t =
  json
    (`Assoc
       [
         ("issuer", `String t.issuer);
         ("authorization_endpoint", `String (t.issuer ^ "/authorize"));
         ("token_endpoint", `String (t.issuer ^ "/token"));
         ("jwks_uri", `String (t.issuer ^ "/jwks"));
       ])

let jwks t =
  let pub = Rsa.pub_of_priv t.key in
  json
    (`Assoc
       [
         ( "keys",
           `List
             [
               `Assoc
                 [
                   ("kty", `String "RSA");
                   ("kid", `String "k1");
                   ("use", `String "sig");
                   ("n", `String (b64 (z pub.n)));
                   ("e", `String (b64 (z pub.e)));
                 ];
             ] );
       ])

let token t params =
  t.token_requests <- params :: t.token_requests;
  let p k = List.assoc_opt k params in
  let fail e = (400, json (`Assoc [ ("error", `String e) ])) in
  match Option.bind (p "code") (Hashtbl.find_opt t.grants) with
  | None -> fail "invalid_grant"
  | Some g ->
      Hashtbl.remove t.grants (Option.get (p "code"));
      if p "grant_type" <> Some "authorization_code" then
        fail "unsupported_grant_type"
      else if p "client_id" <> Some g.client_id then fail "invalid_client"
      else if p "redirect_uri" <> Some g.redirect_uri then fail "invalid_grant"
      else if
        Option.map Keystile_oidc.Oidc.pkce_challenge (p "code_verifier")
        <> Some g.challenge
      then fail "invalid_grant"
      else (200, json (`Assoc [ ("id_token", `String (id_token t g)) ]))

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
  | [ "GET"; "/.well-known/openid-configuration"; _ ] ->
      respond oc (200, discovery t)
  | [ "GET"; "/jwks"; _ ] -> respond oc (200, jwks t)
  | [ "POST"; "/token"; _ ] -> respond oc (token t (parse_form body))
  | _ -> respond oc (404, "{}")

let start ?tls () =
  let fd = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Lwt_unix.setsockopt fd Unix.SO_REUSEADDR true;
  let* () = Lwt_unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, 0)) in
  Lwt_unix.listen fd 16;
  let port =
    match Lwt_unix.getsockname fd with
    | Unix.ADDR_INET (_, p) -> p
    | Unix.ADDR_UNIX _ -> assert false
  in
  let scheme, host =
    match tls with
    | None -> ("http", "127.0.0.1")
    | Some _ -> ("https", "localhost")
  in
  let t =
    {
      issuer = Printf.sprintf "%s://%s:%d" scheme host port;
      key = Rsa.generate ~bits:2048 ();
      grants = Hashtbl.create 4;
      token_requests = [];
    }
  in
  let rec loop () =
    let* client, _ = Lwt_unix.accept fd in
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
                  let+ s = Tls_lwt.Unix.server_of_fd config client in
                  Tls_lwt.of_t s
            in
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

let issuer t = t.issuer
let token_requests t = t.token_requests

(* The browser at the provider: [subject] logs in, and the provider sends
   the browser back with a code. Gives the query of the redirect. The ID token
   says that the user authenticated at [auth_time]: now by default, or not
   at all with [None]. *)
let authorize ?auth_time ?email ?(claims = []) t ~subject authorization_uri =
  let q k = Option.get (Uri.get_query_param authorization_uri k) in
  let now = int_of_float (Ptime.to_float_s (Ptime_clock.now ())) in
  let auth_time = Option.value auth_time ~default:(Some now) in
  let code = b64 (Crypto.random 16) in
  Hashtbl.replace t.grants code
    {
      client_id = q "client_id";
      redirect_uri = q "redirect_uri";
      challenge = q "code_challenge";
      nonce = q "nonce";
      subject;
      auth_time;
      email = Option.value email ~default:(Some (subject ^ "@example.com"));
      claims;
    };
  [ ("state", q "state"); ("code", code) ]
