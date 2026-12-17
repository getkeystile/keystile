open Lwt.Syntax
module Http_client = Keystile_http_client.Http_client

let src = Logs.Src.create "keystile.token" ~doc:"keystile token endpoints"

module Log = (val Logs.src_log src : Logs.LOG)

type token_auth = [ `None | `Basic | `Post ]

let token_auth_of_string = function
  | "none" -> Ok `None
  | "basic" -> Ok `Basic
  | "post" -> Ok `Post
  | s -> Error (Printf.sprintf "token_auth %S is not none, basic or post" s)

let string_of_token_auth = function
  | `None -> "none"
  | `Basic -> "basic"
  | `Post -> "post"

type client = {
  token_url : Uri.t;
  client_id : string;
  token_auth : token_auth;
  client_secret : string option;
  scopes : string option;
}

let check_token_url s =
  let u = Uri.of_string s in
  let path = Uri.path u in
  match (Uri.scheme u, Uri.host u) with
  | Some "https", Some h
    when h <> ""
         && Uri.userinfo u = None
         && Uri.fragment u = None
         && (path = "" || path.[0] = '/') ->
      Ok u
  | _ ->
      Error
        "token_url is not an https URL with a host, without user or fragment"

let check_authorize_url s =
  let u = Uri.of_string s in
  let path = Uri.path u in
  match (Uri.scheme u, Uri.host u) with
  | Some "https", Some h
    when h <> ""
         && Uri.userinfo u = None
         && Uri.fragment u = None
         && (path = "" || path.[0] = '/') ->
      Ok u
  | _ ->
      Error
        "authorize_url is not an https URL with a host, without user or \
         fragment"

let check_client ~token_auth ~client_secret =
  match (token_auth, client_secret) with
  | `None, None | (`Basic | `Post), Some _ -> Ok ()
  | `None, Some _ -> Error "client_secret needs token_auth basic or post"
  | (`Basic | `Post), None ->
      Error "token_auth basic and post need client_secret"

type tokens = {
  access_token : string;
  refresh_token : string option;
  expires_in : int option;
}

type failure = Rejected of string | Unavailable of string

let failure_code = function Rejected s | Unavailable s -> s

type http =
  Uri.t -> headers:(string * string) list -> string -> (int * string) Lwt.t

let max_body = 64 * 1024
let timeout = 10.

let http ?(timeout = timeout) ~authenticator ~allow_address () uri ~headers body
    =
  if Uri.scheme uri <> Some "https" then
    Lwt.fail_with "the token endpoint is not HTTPS"
  else
    Http_client.request ~timeout ~max_body ~allow_address ~authenticator
      ~headers "POST" uri (Some body)

(* The error codes of RFC 6749, section 5.2. Any other code is "other": the
   code is the endpoint's text, and may hold anything. *)
let known_errors =
  [
    "invalid_request";
    "invalid_client";
    "invalid_grant";
    "unauthorized_client";
    "unsupported_grant_type";
    "invalid_scope";
  ]

let error_code body =
  match Yojson.Safe.from_string body with
  | `Assoc l -> (
      match List.assoc_opt "error" l with
      | Some (`String e) when List.mem e known_errors -> e
      | _ -> "other")
  | _ -> "other"
  | exception Yojson.Json_error _ -> "other"

let parse_tokens body =
  let str l k =
    match List.assoc_opt k l with Some (`String s) -> Some s | _ -> None
  in
  match Yojson.Safe.from_string body with
  | `Assoc l -> (
      let expires_in =
        match List.assoc_opt "expires_in" l with
        | Some (`Int n) -> Some n
        | Some (`Float f) when Float.is_integer f && f > 0. && f < 2e9 ->
            Some (int_of_float f)
        | Some (`Intlit _) -> None
        | Some (`String s) -> int_of_string_opt s
        | _ -> None
      in
      let expires_in =
        match expires_in with Some n when n > 0 -> Some n | _ -> None
      in
      (* Bearer, or not said: some providers leave it out. A token of
         another type (DPoP, say) would not work as a bearer token. *)
      let bearer =
        match List.assoc_opt "token_type" l with
        | None -> true
        | Some (`String t) -> String.lowercase_ascii t = "bearer"
        | Some _ -> false
      in
      match str l "access_token" with
      | Some access_token when access_token <> "" && bearer ->
          let refresh_token =
            match str l "refresh_token" with
            | Some "" | None -> None
            | Some r -> Some r
          in
          Some { access_token; refresh_token; expires_in }
      | _ -> None)
  | _ -> None
  | exception Yojson.Json_error _ -> None

let classify status body =
  if status = 200 then
    match parse_tokens body with
    | Some t -> Ok t
    | None -> Error (Rejected "invalid_response")
  else
    let code = Printf.sprintf "HTTP %d %s" status (error_code body) in
    if status >= 500 || status = 408 || status = 429 then
      Error (Unavailable code)
    else Error (Rejected code)

(* Asks the token endpoint with [params], showing the client as it says. *)
let token_request (http : http) c params =
  let headers, params =
    match (c.token_auth, c.client_secret) with
    | `Basic, Some s ->
        ( [
            ( "Authorization",
              "Basic "
              ^ Base64.encode_string
                  (Http_client.form_encode c.client_id
                  ^ ":" ^ Http_client.form_encode s) );
          ],
          params )
    | `Post, Some s ->
        ([], params @ [ ("client_id", c.client_id); ("client_secret", s) ])
    | _ -> ([], params @ [ ("client_id", c.client_id) ])
  in
  Lwt.catch
    (fun () ->
      let+ status, body = http c.token_url ~headers (Http_client.form params) in
      classify status body)
    (function
      | Http_client.Forbidden_address _ ->
          Lwt.return (Error (Rejected "forbidden_address"))
      | Lwt_unix.Timeout -> Lwt.return (Error (Unavailable "timeout"))
      | Http_client.Tls_failed m ->
          Log.warn (fun l -> l "token endpoint: %s" m);
          Lwt.return (Error (Unavailable "request_failed"))
      | _ -> Lwt.return (Error (Unavailable "request_failed")))

let refresh http c ~refresh_token =
  token_request http c
    ([ ("grant_type", "refresh_token"); ("refresh_token", refresh_token) ]
    @ match c.scopes with Some s -> [ ("scope", s) ] | None -> [])

(* Authorization code and PKCE (RFC 6749, section 4.1; RFC 7636). *)

let pkce_challenge verifier =
  Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
    Digestif.SHA256.(to_raw_string (digest_string verifier))

(* Parameters that keystile sets: the same ones in the owner's URL are
   dropped, so that each is sent once. *)
let own_params =
  [
    "response_type";
    "client_id";
    "redirect_uri";
    "scope";
    "state";
    "code_challenge";
    "code_challenge_method";
  ]

let authorization_url ~authorize_url c ~redirect_uri ~state ~verifier =
  let kept =
    List.filter
      (fun (k, _) -> not (List.mem k own_params))
      (Uri.query authorize_url)
  in
  let scope =
    match c.scopes with Some s -> [ ("scope", [ s ]) ] | None -> []
  in
  Uri.with_query authorize_url
    (kept
    @ [
        ("response_type", [ "code" ]);
        ("client_id", [ c.client_id ]);
        ("redirect_uri", [ Uri.to_string redirect_uri ]);
      ]
    @ scope
    @ [
        ("state", [ state ]);
        ("code_challenge", [ pkce_challenge verifier ]);
        ("code_challenge_method", [ "S256" ]);
      ])

let exchange_code http c ~code ~redirect_uri ~verifier =
  token_request http c
    [
      ("grant_type", "authorization_code");
      ("code", code);
      ("redirect_uri", Uri.to_string redirect_uri);
      ("code_verifier", verifier);
    ]
