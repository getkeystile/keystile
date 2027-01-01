open Lwt.Syntax
module Crypto = Keystile_crypto.Crypto

let printable = Keystile_core.Request_syntax.printable

let b64url_decode s =
  Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet s

let parse_json s =
  match Yojson.Safe.from_string s with
  | `Assoc _ as j -> Ok j
  | _ -> Error "not a JSON object"
  | exception Yojson.Json_error m ->
      (* Yojson writes its message on two lines. *)
      Error (printable (String.map (function '\n' -> ' ' | c -> c) m))

let member k = function `Assoc l -> List.assoc_opt k l | _ -> None

let string_member k j =
  match member k j with Some (`String s) -> Some s | _ -> None

(* The provider *)

let loopback = [ "localhost"; "127.0.0.1"; "::1"; "[::1]" ]

(* Uri reads http://127.0.0.1.evil.example/ as the host 127.0.0.1 and the path
   .evil.example/; a path after a host starts with a slash. *)
let secure_uri u =
  let path = Uri.path u in
  (path = "" || path.[0] = '/')
  &&
  match (Uri.scheme u, Uri.host u) with
  | Some "https", Some h -> h <> ""
  | Some "http", Some h -> List.mem (String.lowercase_ascii h) loopback
  | _ -> false

let discovery_uri issuer =
  let base =
    if String.ends_with ~suffix:"/" issuer then
      String.sub issuer 0 (String.length issuer - 1)
    else issuer
  in
  Uri.of_string (base ^ "/.well-known/openid-configuration")

type provider = {
  issuer : string;
  authorization_endpoint : Uri.t;
  token_endpoint : Uri.t;
  jwks_uri : Uri.t;
  token_auth : [ `Basic | `Post ];
}

let provider_of_json ~issuer body =
  let ( let* ) = Result.bind in
  let* j = parse_json body in
  let* () =
    match string_member "issuer" j with
    | Some i when i = issuer -> Ok ()
    | Some i -> Error (Printf.sprintf "the document is for issuer %S" i)
    | None -> Error "the document has no issuer"
  in
  let endpoint k =
    match string_member k j with
    | None -> Error (k ^ " is missing")
    | Some s ->
        let u = Uri.of_string s in
        if secure_uri u then Ok u else Error (k ^ " is not HTTPS")
  in
  let* authorization_endpoint = endpoint "authorization_endpoint" in
  let* token_endpoint = endpoint "token_endpoint" in
  let* jwks_uri = endpoint "jwks_uri" in
  let methods =
    match member "token_endpoint_auth_methods_supported" j with
    | Some (`List l) ->
        List.filter_map (function `String s -> Some s | _ -> None) l
    | _ -> []
  in
  let token_auth =
    if
      (not (List.mem "client_secret_basic" methods))
      && List.mem "client_secret_post" methods
    then `Post
    else `Basic
  in
  Ok { issuer; authorization_endpoint; token_endpoint; jwks_uri; token_auth }

(* Keys *)

type key =
  | Rsa of Mirage_crypto_pk.Rsa.pub
  | Ec of Mirage_crypto_ec.P256.Dsa.pub

type jwk = { kid : string option; alg : string option; key : key }

let jwk_of_json j =
  let ( let* ) = Option.bind in
  let field k =
    Option.bind (string_member k j) (fun s ->
        Result.to_option (b64url_decode s))
  in
  let use_ok =
    match string_member "use" j with None | Some "sig" -> true | _ -> false
  in
  let* () = if use_ok then Some () else None in
  let* key =
    match string_member "kty" j with
    | Some "RSA" ->
        let* n = field "n" in
        let* e = field "e" in
        let z = Mirage_crypto_pk.Z_extra.of_octets_be in
        let* pub =
          Result.to_option (Mirage_crypto_pk.Rsa.pub ~e:(z e) ~n:(z n))
        in
        if Mirage_crypto_pk.Rsa.pub_bits pub >= 2048 then Some (Rsa pub)
        else None
    | Some "EC" when string_member "crv" j = Some "P-256" ->
        let* x = field "x" in
        let* y = field "y" in
        if String.length x <> 32 || String.length y <> 32 then None
        else
          Result.to_option
            (Mirage_crypto_ec.P256.Dsa.pub_of_octets ("\004" ^ x ^ y))
          |> Option.map (fun p -> Ec p)
    | _ -> None
  in
  Some { kid = string_member "kid" j; alg = string_member "alg" j; key }

let jwks_of_json body =
  match parse_json body with
  | Error m -> Error m
  | Ok j -> (
      match member "keys" j with
      | Some (`List l) -> Ok (List.filter_map jwk_of_json l)
      | _ -> Error "the key set has no keys")

(* ID tokens *)

type token_error =
  [ `Malformed of string
  | `Alg of string
  | `Key_mismatch
  | `Unknown_key
  | `Signature
  | `Issuer
  | `Audience
  | `Azp
  | `Expired
  | `Issued_in_future
  | `Too_old
  | `Nonce ]

type claims = {
  sub : string;
  email : string option;
  auth_time : float option;
  payload : (string * Yojson.Safe.t) list;
}

let leeway = 60
let max_age = 600
let sha256 s = Digestif.SHA256.(to_raw_string (digest_string s))

let fits alg k =
  (match (alg, k.key) with
    | "RS256", Rsa _ | "ES256", Ec _ -> true
    | _ -> false)
  && match k.alg with None -> true | Some a -> a = alg

let check_signature k ~input ~signature =
  match k.key with
  | Rsa pub -> (
      String.length signature = (Mirage_crypto_pk.Rsa.pub_bits pub + 7) / 8
      &&
        try
          Mirage_crypto_pk.Rsa.PKCS1.verify
            ~hashp:(function `SHA256 -> true | _ -> false)
            ~key:pub ~signature (`Message input)
        with _ -> false)
  | Ec pub ->
      String.length signature = 64
      && Mirage_crypto_ec.P256.Dsa.verify ~key:pub
           (String.sub signature 0 32, String.sub signature 32 32)
           (sha256 input)

let number k j =
  match member k j with
  | Some (`Int i) -> Some (float_of_int i)
  | Some (`Float f) -> Some f
  | _ -> None

let check_claims ~issuer ~client_id ~nonce ~now j =
  let ( let* ) = Result.bind in
  let now = Ptime.to_float_s now and leeway = float_of_int leeway in
  let* () =
    if string_member "iss" j = Some issuer then Ok () else Error `Issuer
  in
  let* aud =
    match member "aud" j with
    | Some (`String a) -> Ok [ a ]
    | Some (`List l) ->
        Ok (List.filter_map (function `String s -> Some s | _ -> None) l)
    | _ -> Error `Audience
  in
  let* () = if List.mem client_id aud then Ok () else Error `Audience in
  let* () =
    match string_member "azp" j with
    | Some a when a = client_id -> Ok ()
    | Some _ -> Error `Azp
    | None when List.length aud > 1 -> Error `Azp
    | None -> Ok ()
  in
  let* () =
    match number "exp" j with
    | Some exp when exp +. leeway > now -> Ok ()
    | Some _ -> Error `Expired
    | None -> Error (`Malformed "no exp")
  in
  let* () =
    match number "iat" j with
    | Some iat when iat > now +. leeway -> Error `Issued_in_future
    | Some iat when iat < now -. float_of_int max_age -. leeway ->
        Error `Too_old
    | Some _ -> Ok ()
    | None -> Error (`Malformed "no iat")
  in
  let* () =
    match string_member "nonce" j with
    | Some n when Crypto.equal n nonce -> Ok ()
    | _ -> Error `Nonce
  in
  match string_member "sub" j with
  | Some sub when sub <> "" && String.length sub <= 255 ->
      Ok
        {
          sub;
          email = string_member "email" j;
          auth_time = number "auth_time" j;
          payload = (match j with `Assoc l -> l | _ -> []);
        }
  | _ -> Error (`Malformed "no sub")

let verify_id_token ~keys ~issuer ~client_id ~nonce ~now token =
  let ( let* ) = Result.bind in
  let* h, p, s =
    match String.split_on_char '.' token with
    | [ h; p; s ] -> Ok (h, p, s)
    | _ -> Error (`Malformed "not a signed JWT")
  in
  let decode what s =
    match b64url_decode s with
    | Ok d -> Ok d
    | Error _ -> Error (`Malformed ("bad base64url in the " ^ what))
  in
  let json what s =
    let* d = decode what s in
    Result.map_error (fun m -> `Malformed (what ^ ": " ^ m)) (parse_json d)
  in
  let* header = json "header" h in
  let* payload = json "payload" p in
  let* signature = decode "signature" s in
  let* alg =
    match string_member "alg" header with
    | Some ("RS256" as a) | Some ("ES256" as a) -> Ok a
    | Some a -> Error (`Alg a)
    | None -> Error (`Alg "none")
  in
  let* () =
    match member "crit" header with
    | None -> Ok ()
    | Some _ -> Error (`Malformed "crit is not supported")
  in
  let* candidates =
    match string_member "kid" header with
    | Some kid -> (
        match List.filter (fun k -> k.kid = Some kid) keys with
        | [] -> Error `Unknown_key
        | named -> (
            match List.filter (fits alg) named with
            | [] -> Error `Key_mismatch
            | l -> Ok l))
    | None -> (
        match List.filter (fits alg) keys with
        | [] -> Error `Unknown_key
        | l -> Ok l)
  in
  let input = h ^ "." ^ p in
  let* () =
    if List.exists (fun k -> check_signature k ~input ~signature) candidates
    then Ok ()
    else Error `Signature
  in
  check_claims ~issuer ~client_id ~nonce ~now payload

let pkce_challenge verifier = Crypto.base64url (sha256 verifier)

(* The login flow *)

type http = {
  get : Uri.t -> (int * string) Lwt.t;
  post_form :
    Uri.t ->
    headers:(string * string) list ->
    (string * string) list ->
    (int * string) Lwt.t;
}

type config = {
  issuer : string;
  client_id : string;
  client_secret : string option;
  redirect_uri : string;
}

let flow_lifetime = 600

type 'a flow = {
  state : string;
  nonce : string;
  verifier : string;
  expires : float;
  data : 'a;
}

type 'a flows = {
  put : string -> 'a flow -> (unit, string) result Lwt.t;
  take : string -> ('a flow option, string) result Lwt.t;
}

(* Flows are queued in the order they start. All live for the same time, so
   that is also the order they expire in. A key whose flow was taken is
   dropped when it reaches the head. When the table is full, the oldest flow
   is dropped. *)
let memory_flows ?(max_flows = 20_000) () =
  let flows = Hashtbl.create 16 and order = Queue.create () in
  let rec drop_old ~now =
    match Queue.peek_opt order with
    | Some (key, expires)
      when expires <= now
           || (not (Hashtbl.mem flows key))
           || Hashtbl.length flows >= max_flows ->
        ignore (Queue.pop order);
        Hashtbl.remove flows key;
        drop_old ~now
    | _ -> ()
  in
  {
    put =
      (fun key f ->
        drop_old ~now:(f.expires -. float_of_int flow_lifetime);
        Hashtbl.replace flows key f;
        Queue.push (key, f.expires) order;
        Lwt.return (Ok ()));
    take =
      (fun key ->
        let f = Hashtbl.find_opt flows key in
        Hashtbl.remove flows key;
        Lwt.return (Ok f));
  }

type 'a t = {
  config : config;
  http : http;
  flows : 'a flows;
  mutable provider : provider option;
  mutable discovery_tried : float;
  mutable keys : jwk list;
  mutable keys_fetched : float option;
}

let create ?flows ?max_flows config http =
  let flows =
    match flows with Some f -> f | None -> memory_flows ?max_flows ()
  in
  {
    config;
    http;
    flows;
    provider = None;
    discovery_tried = neg_infinity;
    keys = [];
    keys_fetched = None;
  }

let config t = t.config

type identity = {
  issuer : string;
  subject : string;
  email : string option;
  auth_time : float option;
  claims : (string * Yojson.Safe.t) list;
}

(* Creating users *)

type required_claim = { claim : string; value : string }

let required_claim_of_string s =
  match String.index_opt s '=' with
  | None -> Error "the claim must be NAME=VALUE, such as groups=keystile-users"
  | Some i ->
      let claim = String.sub s 0 i
      and value = String.sub s (i + 1) (String.length s - i - 1) in
      let printable x =
        String.for_all (fun c -> c > ' ' && c < '\x7f') x
        && String.length x <= 255
      in
      (* UTF-8 without control characters: C0, DEL and C1 (U+0080 to
         U+009F, encoded as C2 80 to C2 9F). Spaces are allowed. *)
      let value_ok x =
        String.length x <= 255
        && String.is_valid_utf_8 x
        && String.for_all (fun c -> c >= ' ' && c <> '\x7f') x
        &&
        let rec no_c1 i =
          i + 1 >= String.length x
          || (not
                (x.[i] = '\xc2' && x.[i + 1] >= '\x80' && x.[i + 1] <= '\x9f'))
             && no_c1 (i + 1)
        in
        no_c1 0
      in
      if claim = "" || value = "" then
        Error "the claim's name and value must not be empty"
      else if not (printable claim) then
        Error
          "the claim's name must be printable ASCII without spaces, at most \
           255 bytes"
      else if not (value_ok value) then
        Error
          "the claim's value must be UTF-8 without control characters, at most \
           255 bytes"
      else Ok { claim; value }

let string_of_required_claim r = r.claim ^ "=" ^ r.value

let has_claim r (id : identity) =
  match List.assoc_opt r.claim id.claims with
  | Some (`String s) -> s = r.value
  | Some (`List l) ->
      List.exists (function `String s -> s = r.value | _ -> false) l
  | _ -> false

let email_verified (id : identity) =
  match List.assoc_opt "email_verified" id.claims with
  | Some (`Bool b) -> Some b
  | Some (`String "true") -> Some true
  | Some (`String "false") -> Some false
  | _ -> None

(* Letters, digits and the punctuation of RFC 5322's dot-atom, in ASCII: no
   space, control character, quote, angle bracket or backslash, so the
   address is safe in a log line and in the UI. *)
let usable_email e =
  let local_char c =
    match c with
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true
    | c -> String.contains ".!#$%&'*+/=?^_`{|}~-" c
  in
  let domain_char c =
    match c with
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '.' | '-' -> true
    | _ -> false
  in
  let label_ok l =
    l <> ""
    && String.length l <= 63
    && l.[0] <> '-'
    && l.[String.length l - 1] <> '-'
  in
  String.length e <= 254
  &&
  match String.split_on_char '@' e with
  | [ local; domain ] -> (
      local <> ""
      && String.length local <= 64
      && String.for_all local_char local
      && String.for_all domain_char domain
      &&
      match String.split_on_char '.' domain with
      | _ :: _ :: _ as labels -> List.for_all label_ok labels
      | _ -> false)
  | _ -> false

type error =
  [ `No_flow
  | `State
  | `Provider of string
  | `Unavailable of string
  | `Token of token_error ]

let token_error_message : token_error -> string = function
  | `Malformed m -> "malformed ID token: " ^ m
  | `Alg a -> Printf.sprintf "ID token signed with %S, not RS256 or ES256" a
  | `Key_mismatch -> "the ID token's key is not for its algorithm"
  | `Unknown_key -> "the ID token's key is not in the provider's key set"
  | `Signature -> "the ID token's signature is wrong"
  | `Issuer -> "the ID token is from another issuer"
  | `Audience -> "the ID token is for another client"
  | `Azp -> "the ID token was issued to another party"
  | `Expired -> "the ID token has expired"
  | `Issued_in_future -> "the ID token is issued in the future"
  | `Too_old -> "the ID token was issued too long ago"
  | `Nonce -> "the ID token's nonce does not match"

let error_message : error -> string = function
  | `No_flow -> "no login in progress for this browser, or it expired"
  | `State -> "the state does not match"
  | `Provider e -> "the provider answered " ^ e
  | `Unavailable m -> m
  | `Token e -> token_error_message e

let jwks_refresh_interval = 300
let discovery_retry = 10.

let fetch_json what (http : http) uri =
  Lwt.catch
    (fun () ->
      let+ status, body = http.get uri in
      if status = 200 then Ok body
      else Error (Printf.sprintf "%s: HTTP %d" what status))
    (fun e ->
      Lwt.return (Error (Printf.sprintf "%s: %s" what (Printexc.to_string e))))

let provider t ~now =
  match t.provider with
  | Some p -> Lwt.return (Ok p)
  | None when now -. t.discovery_tried < discovery_retry ->
      Lwt.return
        (Error
           (`Unavailable
              "the provider's discovery document failed; try again soon"))
  | None -> (
      t.discovery_tried <- now;
      let+ r =
        fetch_json "discovery document" t.http (discovery_uri t.config.issuer)
      in
      match Result.bind r (provider_of_json ~issuer:t.config.issuer) with
      | Ok p ->
          t.provider <- Some p;
          Ok p
      | Error m -> Error (`Unavailable ("discovery document: " ^ m)))

let discover t ~now =
  Lwt.map (Result.map ignore) (provider t ~now:(Ptime.to_float_s now))

let start ?(fresh = false) t ~now data =
  let now_s = Ptime.to_float_s now in
  let* p = provider t ~now:now_s in
  match p with
  | Error e -> Lwt.return (Error e)
  | Ok p -> (
      let r () = Crypto.base64url (Crypto.random 32) in
      let key = r () in
      let f =
        {
          state = r ();
          nonce = r ();
          verifier = r ();
          expires = now_s +. float_of_int flow_lifetime;
          data;
        }
      in
      let+ stored = t.flows.put key f in
      match stored with
      | Error e ->
          Error (`Unavailable ("the login could not be kept: " ^ printable e))
      | Ok () ->
          let uri =
            Uri.add_query_params' p.authorization_endpoint
              ([
                 ("response_type", "code");
                 ("client_id", t.config.client_id);
                 ("redirect_uri", t.config.redirect_uri);
                 ("scope", "openid email");
                 ("state", f.state);
                 ("nonce", f.nonce);
                 ("code_challenge", pkce_challenge f.verifier);
                 ("code_challenge_method", "S256");
               ]
              @ if fresh then [ ("prompt", "login"); ("max_age", "0") ] else []
              )
          in
          Ok (key, uri))

let with_flows t flows = { t with flows }

let take t ~now flow =
  match flow with
  | None -> Lwt.return (Ok None)
  | Some key ->
      let+ f = t.flows.take key in
      Result.map
        (function Some f when f.expires > now -> Some f | _ -> None)
        f

let form_encode = Keystile_http_client.Http_client.form_encode

let exchange t (p : provider) f code =
  let c = t.config in
  let params =
    [
      ("grant_type", "authorization_code");
      ("code", code);
      ("redirect_uri", c.redirect_uri);
      ("code_verifier", f.verifier);
    ]
  in
  let headers, params =
    match (c.client_secret, p.token_auth) with
    | None, _ -> ([], params @ [ ("client_id", c.client_id) ])
    | Some s, `Post ->
        ([], params @ [ ("client_id", c.client_id); ("client_secret", s) ])
    | Some s, `Basic ->
        ( [
            ( "Authorization",
              "Basic "
              ^ Base64.encode_string
                  (form_encode c.client_id ^ ":" ^ form_encode s) );
          ],
          params )
  in
  Lwt.catch
    (fun () ->
      let+ status, body = t.http.post_form p.token_endpoint ~headers params in
      let j = parse_json body in
      match (status, j) with
      | 200, Ok j -> (
          match string_member "id_token" j with
          | Some tok -> Ok tok
          | None -> Error (`Unavailable "the token endpoint gave no ID token"))
      | _, j ->
          let code =
            match j with
            | Ok j ->
                Option.fold (string_member "error" j) ~some:printable
                  ~none:"no error code"
            | Error _ -> "no error code"
          in
          let m = Printf.sprintf "token endpoint: HTTP %d, %s" status code in
          if status >= 400 && status < 500 then Error (`Provider m)
          else Error (`Unavailable m))
    (fun e ->
      Lwt.return
        (Error (`Unavailable ("token endpoint: " ^ Printexc.to_string e))))

let refresh_keys t (p : provider) ~now =
  let+ r = fetch_json "key set" t.http p.jwks_uri in
  match Result.bind r jwks_of_json with
  | Ok keys ->
      t.keys <- keys;
      t.keys_fetched <- Some now;
      Ok ()
  | Error m -> Error (`Unavailable ("key set: " ^ m))

let verify t (p : provider) f ~now token =
  let now_s = Ptime.to_float_s now in
  let check () =
    verify_id_token ~keys:t.keys ~issuer:p.issuer ~client_id:t.config.client_id
      ~nonce:f.nonce ~now token
  in
  let due () =
    match t.keys_fetched with
    | None -> true
    | Some at -> now_s -. at >= float_of_int jwks_refresh_interval
  in
  let* first =
    if t.keys_fetched = None then refresh_keys t p ~now:now_s
    else Lwt.return (Ok ())
  in
  match first with
  | Error e -> Lwt.return (Error e)
  | Ok () -> (
      match check () with
      | Error `Unknown_key when due () -> (
          let+ r = refresh_keys t p ~now:now_s in
          match r with
          | Error e -> Error e
          | Ok () -> Result.map_error (fun e -> `Token e) (check ()))
      | r -> Lwt.return (Result.map_error (fun e -> `Token e) r))

let finish t ~now ~flow query =
  let now_s = Ptime.to_float_s now in
  let* taken = take t ~now:now_s flow in
  match taken with
  | Error e ->
      Lwt.return
        (Error (`Unavailable ("the login could not be read: " ^ printable e)))
  | Ok None -> Lwt.return (Error `No_flow)
  | Ok (Some f) -> (
      let q k = List.assoc_opt k query in
      match q "state" with
      | Some s when Crypto.equal s f.state -> (
          match (q "error", q "code") with
          | Some e, _ -> Lwt.return (Error (`Provider (printable e)))
          | None, None ->
              Lwt.return (Error (`Unavailable "the provider gave no code"))
          | None, Some code -> (
              let* p = provider t ~now:now_s in
              match p with
              | Error e -> Lwt.return (Error e)
              | Ok p -> (
                  let* tok = exchange t p f code in
                  match tok with
                  | Error e -> Lwt.return (Error e)
                  | Ok tok -> (
                      let+ r = verify t p f ~now tok in
                      match r with
                      | Error e -> Error e
                      | Ok c ->
                          Ok
                            ( {
                                issuer = p.issuer;
                                subject = c.sub;
                                email = c.email;
                                auth_time = c.auth_time;
                                claims = c.payload;
                              },
                              f.data )))))
      | _ -> Lwt.return (Error `State))
