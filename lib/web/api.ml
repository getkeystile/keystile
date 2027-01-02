open Lwt.Syntax
open Keystile_core
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto

(* An action of the Web UI that waits until the user confirms it is them.
   See "Confirming it is you" in site/src/content/docs/how-it-works/web-ui.md. *)
type reauth = {
  reauth_user : string;
  session_hash : string;
  csrf : string;
  path : string;
  form : (string * string) list;
  back : string;
  created : float;
  asked_provider : float option;
  confirmed : bool;
}

(* What a login with the OpenID Connect provider is for. *)
type intent =
  | Log_in
  | Link of {
      user_id : string;
      link_url : string option;
      session_hash : string option;
    }
  | Reauth of reauth

type oidc = {
  client : intent Keystile_oidc.Oidc.t;
  name : string;
  create_users : Keystile_oidc.Oidc.required_claim option;
}

module Oidc = Keystile_oidc.Oidc

let intent_to_json = function
  | Log_in -> `Assoc [ ("intent", `String "log_in") ]
  | Link { user_id; link_url; session_hash } ->
      let opt = function Some s -> `String s | None -> `Null in
      `Assoc
        [
          ("intent", `String "link");
          ("user_id", `String user_id);
          ("link_url", opt link_url);
          ("session_hash", opt session_hash);
        ]
  | Reauth r ->
      `Assoc
        [
          ("intent", `String "reauth");
          ("user_id", `String r.reauth_user);
          ("session_hash", `String r.session_hash);
          ("csrf", `String r.csrf);
          ("path", `String r.path);
          ("back", `String r.back);
          ( "form",
            `List
              (List.map (fun (k, v) -> `List [ `String k; `String v ]) r.form)
          );
          ("created", `Float r.created);
          ( "asked_provider",
            match r.asked_provider with Some f -> `Float f | None -> `Null );
          ("confirmed", `Bool r.confirmed);
        ]

let intent_of_json j =
  let open Yojson.Safe.Util in
  match member "intent" j with
  | `String "log_in" -> Log_in
  | `String "link" ->
      Link
        {
          user_id = to_string (member "user_id" j);
          link_url = to_string_option (member "link_url" j);
          session_hash = to_string_option (member "session_hash" j);
        }
  | `String "reauth" ->
      let pair = function
        | `List [ `String k; `String v ] -> (k, v)
        | j -> raise (Type_error ("not a field", j))
      in
      Reauth
        {
          reauth_user = to_string (member "user_id" j);
          session_hash = to_string (member "session_hash" j);
          csrf = Option.value ~default:"" (to_string_option (member "csrf" j));
          path = to_string (member "path" j);
          back = to_string (member "back" j);
          form = List.map pair (to_list (member "form" j));
          created = to_number (member "created" j);
          asked_provider = to_number_option (member "asked_provider" j);
          confirmed = to_bool (member "confirmed" j);
        }
  | _ -> raise (Type_error ("unknown intent", j))

(* Logins that wait for the provider, in the database: sealed with the data
   key, under the hash of the cookie's key. *)
let oidc_flows ?(max_flows = 20_000) store dek : intent Oidc.flows =
  let context key_hash = "keystile:oidc_flow:" ^ key_hash in
  {
    put =
      (fun key (f : intent Oidc.flow) ->
        let key_hash = Crypto.hash_token key in
        let plain =
          Yojson.Safe.to_string
            (`Assoc
               [
                 ("state", `String f.state);
                 ("nonce", `String f.nonce);
                 ("verifier", `String f.verifier);
                 ("expires", `Float f.expires);
                 ("data", intent_to_json f.data);
               ])
        in
        let expires_at = Option.get (Ptime.of_float_s f.expires) in
        let now =
          Option.get
            (Ptime.of_float_s (f.expires -. float_of_int Oidc.flow_lifetime))
        in
        Lwt.map
          (Result.map_error Store.error_message)
          (Store.put_oidc_flow store ~key_hash
             ~ciphertext:(Crypto.seal dek ~context:(context key_hash) plain)
             ~expires_at ~now ~max_flows));
    take =
      (fun key ->
        let key_hash = Crypto.hash_token key in
        let+ r = Store.take_oidc_flow store ~key_hash in
        match r with
        | Error e -> Error (Store.error_message e)
        | Ok None -> Ok None
        | Ok (Some c) -> (
            match Crypto.open_ dek ~context:(context key_hash) c with
            | Error e -> Error e
            | Ok plain -> (
                let open Yojson.Safe.Util in
                try
                  let j = Yojson.Safe.from_string plain in
                  Ok
                    (Some
                       {
                         Oidc.state = to_string (member "state" j);
                         nonce = to_string (member "nonce" j);
                         verifier = to_string (member "verifier" j);
                         expires = to_number (member "expires" j);
                         data = intent_of_json (member "data" j);
                       })
                with Yojson.Json_error m | Type_error (m, _) -> Error m)));
  }

type t = {
  store : Store.t;
  dek : Crypto.key;
  proxy : (string * int) option;
  scrypt : Crypto.scrypt_params;
  now : unit -> Ptime.t;
  limiter : Limiter.t;
  secure_cookies : bool;
  oidc : oidc option;
  password_login : bool;
  max_sessions_per_agent : int;
  oauth : Keystile_oauth.Oauth.http;
  connect_callback : Uri.t option;
  api_url : string option;
}

let min_ttl = 5 * 60
let max_ttl = 7 * 24 * 3600
let default_ttl = 24 * 3600

(* Responses *)

let json ?(status = `OK) v = Dream.json ~status (Yojson.Safe.to_string v)

let error status code message =
  json ~status
    (`Assoc [ ("error", `String code); ("message", `String message) ])

let bad_request m = error `Bad_Request "bad_request" m
let unauthorized m = error `Unauthorized "unauthorized" m
let not_found m = error `Not_Found "not_found" m
let unprocessable m = error (`Status 422) "invalid" m

let store_error (e : Store.error) =
  match e with
  | Not_found m -> not_found m
  | Conflict m -> error `Conflict "conflict" m
  | Invalid m -> unprocessable m
  | Forbidden m -> error `Forbidden "forbidden" m
  | Db m ->
      Dream.error (fun log -> log "database: %s" m);
      error `Internal_Server_Error "internal" "database error"

let no_content () = Dream.empty `No_Content

(* Runs a store call and answers with its error, or continues. *)
let ( let*! ) p f =
  let* r = p in
  match r with Ok x -> f x | Error e -> store_error e

let ( let*? ) r f = match r with Ok x -> f x | Error m -> unprocessable m

(* JSON *)

let time t = `String (Ptime.to_rfc3339 ~frac_s:3 ~tz_offset_s:0 t)
let opt f = function None -> `Null | Some x -> f x
let str s = `String s

let user_json (u : Store.user) =
  `Assoc
    [
      ("id", str u.id);
      ("email", str u.email);
      ("instance_role", str (Role.string_of_instance u.instance_role));
      ("created_at", time u.created_at);
    ]

let identity_json (i : Store.identity) =
  `Assoc
    [
      ("id", str i.id);
      ("issuer", str i.issuer);
      ("subject", str i.subject);
      ("email", opt str i.email);
      ("created_at", time i.created_at);
      ("last_login_at", opt time i.last_login_at);
    ]

let token_json (k : Store.api_token) =
  `Assoc
    [
      ("id", str k.id);
      ("name", str k.name);
      ("created_at", time k.created_at);
      ("last_used_at", opt time k.last_used_at);
      ("expires_at", opt time k.expires_at);
    ]

let vault_json (v : Store.vault) =
  `Assoc
    [
      ("id", str v.id);
      ("name", str v.name);
      ("unmatched_host_policy", str (Decision.string_of_policy v.policy));
      ("proposals_enabled", `Bool v.proposals_enabled);
      ("created_at", time v.created_at);
      ("updated_at", time v.updated_at);
    ]

let oauth_json (o : Store.oauth_info) =
  `Assoc
    [
      ("token_url", str o.client.token_url);
      ("client_id", str o.client.client_id);
      ( "token_auth",
        str (Keystile_oauth.Oauth.string_of_token_auth o.client.token_auth) );
      ("scopes", opt str o.client.scopes);
      ("expires_at", opt time o.expires_at);
      ("last_refreshed_at", opt time o.last_refreshed_at);
      ("last_error", opt str o.last_error);
      ("last_error_at", opt time o.last_error_at);
      ("stopped", `Bool o.stopped);
    ]

(* [details]: the OAuth client and state, for a member of the vault or more;
   a proxy reads only the key and the type. *)
let credential_json ~details (c : Store.credential) =
  `Assoc
    ([
       ("key", str c.key);
       ("type", str (if c.oauth = None then "static" else "oauth"));
     ]
    @ (match c.oauth with
      | Some o when details -> [ ("oauth", oauth_json o) ]
      | _ -> [])
    @ [ ("created_at", time c.created_at); ("updated_at", time c.updated_at) ])

let service_json (s : Store.service) =
  match Json.service_to_json s.service with
  | `Assoc fields ->
      `Assoc
        ((("id", str s.id) :: fields)
        @ [
            ("created_at", time s.created_at); ("updated_at", time s.updated_at);
          ])
  | j -> j

let agent_json (a : Store.agent) =
  `Assoc
    [
      ("id", str a.id);
      ("name", str a.name);
      ("description", str a.description);
      ("created_at", time a.created_at);
      ("updated_at", time a.updated_at);
    ]

let log_json (l : Store.log_entry) =
  `Assoc
    [
      ("id", `Int l.log_id);
      ("time", time l.time);
      ("agent", str l.agent_name);
      ("session_id", opt str l.session_id);
      ("session_label", opt str l.session_label);
      ("agent_token_id", opt str l.agent_token_id);
      ("agent_token_name", opt str l.agent_token_name);
      ("method", str l.meth);
      ("scheme", str l.scheme);
      ("host", str l.host);
      ("port", `Int l.port);
      ("path", str l.path);
      ("service", opt str l.service_name);
      ("decision", str l.decision);
      ("credential_keys", `List (List.map str l.credential_keys));
      ("status", `Int l.status);
      ("upstream_status", opt (fun i -> `Int i) l.upstream_status);
      ("error", opt str l.error);
      ("duration_ms", `Int l.duration_ms);
      ("request_bytes", `Int l.request_bytes);
      ("response_bytes", `Int l.response_bytes);
    ]

(* Request bodies *)

(* Yojson's message quotes the body from where it breaks, which can be a
   credential's value: only its position, "Line 1, bytes 20-23", is kept. *)
let invalid_json m =
  let first = List.hd (String.split_on_char '\n' m) in
  match
    Scanf.sscanf first "Line %d, bytes %d-%d:%!" (fun l a b -> (l, a, b))
  with
  | l, a, b ->
      Printf.sprintf "the body is not valid JSON (line %d, bytes %d-%d)" l a b
  | exception _ -> "the body is not valid JSON"

(* [fields] are the keys the route reads; any other key is refused, so that a
   misspelled or newer field is not dropped without a word. *)
let body_json req fields f =
  let* body = Dream.body req in
  match Yojson.Safe.from_string body with
  | `Assoc _ as j -> (
      match Json.only fields j with Ok () -> f j | Error m -> unprocessable m)
  | _ -> bad_request "the body must be a JSON object"
  | exception Yojson.Json_error m -> bad_request (invalid_json m)

let member k j = Yojson.Safe.Util.member k j

let field_string ?(required = true) k j =
  match member k j with
  | `String s -> Ok (Some s)
  | `Null when not required -> Ok None
  | `Null -> Error (Printf.sprintf "%s is required" k)
  | _ -> Error (Printf.sprintf "%s must be a string" k)

let field_int k j =
  match member k j with
  | `Int i -> Ok (Some i)
  | `Null -> Ok None
  | _ -> Error (Printf.sprintf "%s must be an integer" k)

let expires_after t s =
  if s > 0 then Ptime.add_span (t.now ()) (Ptime.Span.of_int_s s) else None

(* When a new token expires: never, if the field is left out or null. *)
let field_expiry t j =
  let k = "expires_in_seconds" in
  match field_int k j with
  | Error e -> Error e
  | Ok None -> Ok None
  | Ok (Some s) -> (
      match expires_after t s with
      | Some e -> Ok (Some e)
      | None ->
          Error
            (k
           ^ " must be 1 or more, and end before the year 10000; leave it out \
              for no expiry"))

let required k j =
  match field_string k j with
  | Ok (Some s) -> Ok s
  | Ok None -> Error (Printf.sprintf "%s is required" k)
  | Error e -> Error e

let policy_field j =
  match field_string ~required:false "unmatched_host_policy" j with
  | Ok None -> Ok None
  | Ok (Some p) -> Result.map Option.some (Decision.policy_of_string p)
  | Error e -> Error e

(* Paging: items sorted by a key; the cursor is the last key, in base64url. *)

let encode_cursor s =
  Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet s

let decode_cursor s =
  Result.to_option
    (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet s)

let limit req =
  match Option.bind (Dream.query req "limit") int_of_string_opt with
  | Some n when n >= 1 -> min n 1000
  | _ -> 100

let page req ~key to_json items =
  let items = List.sort (fun a b -> compare (key a) (key b)) items in
  let items =
    match Option.bind (Dream.query req "cursor") decode_cursor with
    | None -> items
    | Some after -> List.filter (fun x -> key x > after) items
  in
  let n = limit req in
  let rec take i acc = function
    | x :: rest when i < n -> take (i + 1) (x :: acc) rest
    | rest -> (List.rev acc, rest <> [])
  in
  let shown, more = take 0 [] items in
  let next =
    match (more, List.rev shown) with
    | true, last :: _ -> `String (encode_cursor (key last))
    | _ -> `Null
  in
  json
    (`Assoc [ ("items", `List (List.map to_json shown)); ("next_cursor", next) ])

(* Authentication *)

let user_field : Store.user Dream.field = Dream.new_field ~name:"user" ()

let run_field : Store.run_token Dream.field =
  Dream.new_field ~name:"run-token" ()

let bearer req =
  match Dream.header req "Authorization" with
  | Some v
    when String.length v > 7
         && String.lowercase_ascii (String.sub v 0 7) = "bearer " ->
      Some (String.trim (String.sub v 7 (String.length v - 7)))
  | _ -> None

let api_user t req =
  match bearer req with
  | Some token when Crypto.token_kind token = Some Crypto.Api ->
      Store.find_api_token t.store ~token_hash:(Crypto.hash_token token)
        ~now:(t.now ())
  | _ -> Lwt.return (Ok None)

let run_token t req =
  match bearer req with
  | Some token when Crypto.token_kind token = Some Crypto.Run ->
      Store.find_run_token t.store ~token_hash:(Crypto.hash_token token)
        ~now:(t.now ())
  | _ -> Lwt.return (Ok None)

let forbidden m = error `Forbidden "forbidden" m

(* [check k] checks the request, then goes on with [k]. A write in [k] that
   the store refuses, because what was checked no longer holds, is answered
   by checking again: as if the request had come only now. [otherwise] is for
   a check that holds again by then. [only]: the refusals that are this
   check's; the others are for a check around it. *)
let rechecked ?(only = fun _ -> true) ~otherwise check k =
  Lwt.catch
    (fun () -> check k)
    (function
      | Store.Refused r when only r -> check (fun _ -> otherwise ())
      | e -> Lwt.reraise e)

let access_changed () =
  forbidden "your access changed while the request was handled; try again"

(* The routes' permissions. [Instance r]: an API token of a user whose role
   on the instance is [r] or more. [Vault]: of a member of the vault in the
   path with the role [role] or more, or with [owners], of any owner.
   [Session]: any user's API token, or a run token for its own agent, vault
   and sessions; the handler checks the user's role on the vault.
   [User_or_agent]: any user's API token, or an agent's session token.
   [Agent]: an agent's session token, for its own vault. *)
type auth =
  | Public
  | Session
  | User_or_agent
  | Agent
  | Instance of Role.instance
  | Vault of { role : Role.vault; owners : bool }
  | And_handler of auth * Store.expected list

let needs_role need =
  forbidden
    (Printf.sprintf "this needs the %s role on the instance"
       (Role.string_of_instance need))

let needs_vault_role need =
  forbidden
    (Printf.sprintf "this needs the %s role on the vault"
       (Role.string_of_vault need))

(* The vault of the path, and the caller's role there, set by [Vault]. *)
let vault_field : (Store.vault * Role.vault option) Dream.field =
  Dream.new_field ~name:"vault" ()

(* A vault that the caller is not a member of is answered as one that does
   not exist, so that its name tells nothing. *)
let no_vault name = store_error (Store.Not_found ("vault " ^ name))

let check_vault t ~role ~owners (u : Store.user) handler req =
  let name = Dream.param req "vault" in
  let*! v = Store.get_vault t.store name in
  let*! r = Store.vault_role t.store ~vault_id:v.id ~user_id:u.id in
  let pass () =
    Dream.set_field req vault_field (v, r);
    Store.requiring
      (Vault { vault_id = v.id; role; owners })
      (fun () -> handler req)
  in
  match r with
  | Some r when Role.vault_at_least role r -> pass ()
  | _ when owners && u.instance_role = Role.Owner -> pass ()
  | Some _ -> needs_vault_role role
  | None -> no_vault name

type need = Need_instance of Role.instance | Need_vault of Role.vault * bool

(* A user's API token that [need] allows; with [~run:true], a run token too.
   Without it, a valid run token is 403, so that the agent learns what it
   lacks. *)
let user_actor ?auth_id ~auth_kind (u : Store.user) =
  {
    Store.actor_kind = "user";
    actor_id = Some u.id;
    actor_label = u.email;
    auth_kind;
    auth_id;
  }

let run_actor (r : Store.run_token) =
  {
    Store.actor_kind = "agent";
    actor_id = Some r.agent_id;
    actor_label = r.agent_name;
    auth_kind = "run_token";
    auth_id = Some r.id;
  }

let authenticate ?(run = false) ~need t handler req =
  rechecked ~otherwise:access_changed
    (fun handler ->
      let*! user = api_user t req in
      let as_user (u, token_id) f =
        Dream.set_field req user_field u;
        Store.as_actor
          ~access:(Store.proven_by ~now:t.now (Api_token token_id))
          (user_actor ~auth_kind:"api_token" ~auth_id:token_id u)
          f
      in
      match (user, need) with
      | Some ((u, _) as ut), Need_instance need
        when Role.instance_at_least need u.instance_role ->
          as_user ut (fun () ->
              Store.requiring (Instance need) (fun () -> handler req))
      | Some _, Need_instance need -> needs_role need
      | Some ((u, _) as ut), Need_vault (role, owners) ->
          as_user ut (fun () -> check_vault t ~role ~owners u handler req)
      | None, _ -> (
          let*! r = run_token t req in
          match r with
          | Some r when run ->
              Dream.set_field req run_field r;
              Store.as_actor
                ~access:(Store.proven_by ~now:t.now (Run_token r.id))
                (run_actor r) (fun () -> handler req)
          | Some _ ->
              forbidden
                "a run token can only create and revoke the sessions of its \
                 agent"
          | None -> unauthorized "an API token is required"))
    handler

(* The session of an agent's session token, set by [Agent] and
   [User_or_agent]. *)
let session_field : Store.usable Dream.field =
  Dream.new_field ~name:"session" ()

let agent_actor (u : Store.usable) =
  {
    Store.actor_kind = "agent";
    actor_id = Some u.agent_id;
    actor_label = u.agent_name;
    auth_kind = "session";
    auth_id = Some u.session_id;
  }

(* A session token that the proxy would take, as the agent; else [other]. *)
let agent_session t ~other handler req =
  rechecked ~otherwise:access_changed
    (fun handler ->
      match bearer req with
      | Some tok when Crypto.token_kind tok = Some Crypto.Proxy_session -> (
          let*! usable =
            Store.find_usable_session t.store
              ~token_hash:(Crypto.hash_token tok) ~now:(t.now ())
          in
          match usable with
          | Some u ->
              Dream.set_field req session_field u;
              Store.as_actor
                ~access:(Store.proven_by ~now:t.now (Session u.session_id))
                (agent_actor u) (fun () -> handler req)
          | None -> unauthorized "the session is not valid")
      | _ -> other req)
    handler

(* Any user's API token, or a session token. A run token is 403, as
   elsewhere. *)
let user_or_agent t handler req =
  agent_session t handler req
    ~other:(authenticate ~need:(Need_instance Role.No_access) t handler)

(* Only a session token: a user's API token or a run token is 403. *)
let agent_only t handler req =
  agent_session t handler req ~other:(fun req ->
      match bearer req with
      | Some _ ->
          let*! user = api_user t req in
          let*! run = run_token t req in
          if user = None && run = None then
            unauthorized "a session token is required"
          else forbidden "this needs an agent's session token"
      | None -> unauthorized "a session token is required")

let current_session req = Option.get (Dream.field req session_field)
let current_user req = Option.get (Dream.field req user_field)
let current_run req = Dream.field req run_field

(* Users and passwords *)

let hash_password t password =
  Scrypt_slot.run (fun () -> Crypto.hash_password ~params:t.scrypt password)

let get_users t req =
  let*! users = Store.list_users t.store in
  page req ~key:(fun (u : Store.user) -> u.email) user_json users

let instance_role_field j =
  match field_string ~required:false "instance_role" j with
  | Ok None -> Ok None
  | Ok (Some r) -> Result.map Option.some (Role.instance_of_string r)
  | Error e -> Error e

(* Without [instance_role], a new user can only reach its own account until it
   is given a role. *)
let post_users t req =
  body_json req [ "email"; "password"; "instance_role" ] (fun j ->
      let*? email = required "email" j in
      let*? password = required "password" j in
      let*? role = instance_role_field j in
      let*? () = Master_key.check_password "password" password in
      let* password_hash = hash_password t password in
      let*! u =
        Store.create_user t.store ~email ~password_hash
          ~instance_role:(Option.value role ~default:Role.No_access)
      in
      json ~status:`Created (user_json u))

let patch_user t req =
  body_json req [ "instance_role" ] (fun j ->
      let*? role = instance_role_field j in
      match role with
      | None -> unprocessable "instance_role is required"
      | Some role ->
          let*! u =
            Store.set_instance_role t.store (Dream.param req "id") role
          in
          json (user_json u))

let get_user t req =
  let*! u = Store.get_user t.store (Dream.param req "id") in
  let*! ids = Store.list_identities ~user_id:u.id t.store in
  match user_json u with
  | `Assoc fields ->
      json
        (`Assoc (fields @ [ ("identities", `List (List.map identity_json ids)) ]))
  | j -> json j

(* Identities at the OpenID Connect provider. Linking needs a browser: the
   Web UI, or a link URL. *)

let identities_page req ids =
  page req
    ~key:(fun (i : Store.identity) ->
      Ptime.to_rfc3339 ~frac_s:6 i.created_at ^ i.id)
    identity_json ids

let get_my_identities t req =
  let u = current_user req in
  let*! ids = Store.list_identities ~user_id:u.id t.store in
  identities_page req ids

let delete_my_identity t req =
  let u = current_user req in
  let*! () =
    Store.delete_identity t.store ~user_id:u.id (Dream.param req "id")
  in
  no_content ()

let delete_user_identity t req =
  let*! u = Store.get_user t.store (Dream.param req "id") in
  let*! () =
    Store.delete_identity t.store ~user_id:u.id (Dream.param req "identity")
  in
  no_content ()

let link_url_lifetime = 24 * 3600

(* <public URL>/oidc/link#<code>: the code is in the fragment, so that it
   stays out of the request logs. *)
let new_link_url t ~created_by (u : Store.user) =
  match t.oidc with
  | None -> Lwt.return (Error `No_provider)
  | Some o ->
      let code = Crypto.base64url (Crypto.random 32) in
      let expires_at =
        Option.get
          (Ptime.add_span (t.now ()) (Ptime.Span.of_int_s link_url_lifetime))
      in
      let+ r =
        Store.create_link_url t.store ~user_id:u.id
          ~token_hash:(Crypto.hash_token code) ~created_by ~expires_at
      in
      let callback = (Keystile_oidc.Oidc.config o.client).redirect_uri in
      let base =
        String.sub callback 0
          (String.length callback - String.length "/callback")
      in
      Result.map
        (fun l -> (base ^ "/link#" ^ code, l))
        (Result.map_error (fun e -> `Store e) r)

let link_url_fields (l : Store.link_url) =
  [
    ("id", str l.id);
    ("user_id", str l.user_id);
    ("email", str l.email);
    ("created_by", str l.created_by_email);
    ("created_at", time l.created_at);
    ("expires_at", time l.expires_at);
  ]

let post_link_urls t req =
  let*! u = Store.get_user t.store (Dream.param req "id") in
  let* r = new_link_url t ~created_by:(current_user req).id u in
  match r with
  | Ok (url, l) ->
      json ~status:`Created (`Assoc (link_url_fields l @ [ ("url", str url) ]))
  | Error `No_provider ->
      error `Conflict "conflict" "the server has no OpenID Connect provider"
  | Error (`Store e) -> store_error e

let get_link_urls t req =
  let*! urls = Store.list_link_urls t.store ~now:(t.now ()) in
  page req
    ~key:(fun (l : Store.link_url) ->
      Ptime.to_rfc3339 ~frac_s:6 l.created_at ^ l.id)
    (fun l -> `Assoc (link_url_fields l))
    urls

let delete_link_url t req =
  let*! () =
    Store.delete_link_url t.store ~now:(t.now ()) (Dream.param req "id")
  in
  no_content ()

let delete_user t req =
  let*! () = Store.delete_user t.store (Dream.param req "id") in
  no_content ()

(* API tokens. POST also takes a user's email and password (HTTP Basic), so
   that the first token can be made without the Web UI. *)

let basic req =
  match Dream.header req "Authorization" with
  | Some v
    when String.length v > 6
         && String.lowercase_ascii (String.sub v 0 6) = "basic " -> (
      match
        Base64.decode (String.trim (String.sub v 6 (String.length v - 6)))
      with
      | Ok d -> (
          match String.index_opt d ':' with
          | Some i ->
              Some
                ( String.sub d 0 i,
                  String.sub d (i + 1) (String.length d - i - 1) )
          | None -> None)
      | Error _ -> None)
  | _ -> None

let dummy = ref None

(* Only in the slot: [dummy] has no lock of its own. *)
let dummy_hash t =
  match !dummy with
  | Some (params, hash) when params = t.scrypt -> hash
  | _ ->
      let hash = Crypto.hash_password ~params:t.scrypt "keystile dummy" in
      dummy := Some (t.scrypt, hash);
      hash

let too_many_attempts = "too many failed attempts; try again later"

let password_user t req ~email ~password =
  let keys = Limiter.keys Login ~client:(Dream.client req) ~email in
  (* The attempt counts as failed until it succeeds. *)
  if not (Limiter.reserve t.limiter ~now:(t.now ()) keys) then
    Lwt.return (Error (`Too_many too_many_attempts))
  else
    let* r = Store.find_user_by_email t.store email in
    match r with
    | Error e -> Lwt.return (Error (`Store e))
    | Ok found -> (
        (* An unknown email takes as long as a wrong password. *)
        let* ok =
          Scrypt_slot.run (fun () ->
              Crypto.verify_password password
                ~hash:
                  (match found with
                  | Some u -> u.password_hash
                  | None -> dummy_hash t))
        in
        match found with
        | Some u when ok ->
            Limiter.succeeded t.limiter keys;
            Lwt.return (Ok u)
        | _ -> Lwt.return (Error `Wrong))

(* The password that [password_user] checked, as long as it is the user's. *)
let password_proof (u : Store.user) =
  Store.Password { user_id = u.id; hash = u.password_hash }

let password_changed = function
  | Store.No_proof (Password _) -> true
  | _ -> false

(* For the user that [password_user] gave: [`Wrong] when the password was
   changed since then. *)
let change_password t (u : Store.user) ~keep_hash next =
  let* hash = hash_password t next in
  Lwt.catch
    (fun () ->
      Store.proving (password_proof u) (fun () ->
          Lwt.map
            (Result.map_error (fun e -> `Store e))
            (Store.change_password t.store ~user_id:u.id ~keep_hash hash)))
    (function
      | Store.Refused r when password_changed r -> Lwt.return (Error `Wrong)
      | e -> Lwt.reraise e)

(* A failure is recorded as the user it was for. *)
let record_failed_reauth t ~user_id reason =
  let+ r = Store.record_failed_reauth t.store ~user_id ~reason in
  match r with
  | Ok () -> ()
  | Error e ->
      Dream.error (fun log ->
          log "recording a failed confirmation: %s" (Store.error_message e))

let put_password t req =
  body_json req [ "current"; "new" ] (fun j ->
      let*? current = required "current" j in
      let*? next = required "new" j in
      let*? () = Master_key.check_password "new password" next in
      let u = current_user req in
      (* As at the login, with its limit on failures. *)
      let* r = password_user t req ~email:u.email ~password:current in
      let* r =
        match r with
        | Ok found when found.id = u.id ->
            change_password t found ~keep_hash:None next
        | Ok _ -> Lwt.return (Error `Wrong)
        | Error _ as e -> Lwt.return e
      in
      match r with
      | Ok (_ : int) -> no_content ()
      | Error (`Too_many m) ->
          let* () = record_failed_reauth t ~user_id:u.id "too_many_attempts" in
          error `Too_Many_Requests "too_many_attempts" m
      | Error (`Store e) -> store_error e
      | Error `Wrong ->
          let* () = record_failed_reauth t ~user_id:u.id "wrong_password" in
          error `Forbidden "forbidden" "the current password is wrong")

let get_tokens t req =
  let u = current_user req in
  let*! tokens = Store.list_api_tokens t.store ~user_id:u.id in
  page req
    ~key:(fun (k : Store.api_token) -> k.name ^ "\000" ^ k.id)
    token_json tokens

let create_token t req (u : Store.user) =
  body_json req [ "name"; "expires_in_seconds" ] (fun j ->
      let*? name = required "name" j in
      let*? expires_at = field_expiry t j in
      if name = "" || String.length name > 100 then
        unprocessable "name must have 1 to 100 characters"
      else
        let token = Crypto.new_token Crypto.Api in
        let*! k =
          Store.create_api_token t.store ~user_id:u.id ~name
            ~token_hash:(Crypto.hash_token token) ~expires_at
        in
        match token_json k with
        | `Assoc fields ->
            json ~status:`Created (`Assoc (fields @ [ ("token", str token) ]))
        | j -> json ~status:`Created j)

let post_tokens t req =
  match basic req with
  | Some _ when not t.password_login ->
      forbidden "logging in with a password is turned off; use an API token"
  | Some (email, password) -> (
      let wrong () = unauthorized "wrong email or password" in
      let* r = password_user t req ~email ~password in
      match r with
      | Ok u ->
          Lwt.catch
            (fun () ->
              Store.as_actor
                ~access:(Store.proven_by ~now:t.now (password_proof u))
                (user_actor ~auth_kind:"password" u)
                (fun () -> create_token t req u))
            (function Store.Refused _ -> wrong () | e -> Lwt.reraise e)
      | Error (`Too_many m) -> error `Too_Many_Requests "too_many_attempts" m
      | Error `Wrong -> wrong ()
      | Error (`Store e) -> store_error e)
  | None ->
      authenticate ~need:(Need_instance Role.No_access) t
        (fun req -> create_token t req (current_user req))
        req

let delete_token t req =
  let u = current_user req in
  let*! () =
    Store.delete_api_token t.store ~user_id:u.id (Dream.param req "id")
  in
  no_content ()

(* Vaults *)

(* The vault of the path, which [Vault] found. *)
let vault_param _t req f =
  match Dream.field req vault_field with
  | Some (v, _) -> f v
  | None -> no_vault (Dream.param req "vault")

(* Owners see every vault; the others, the vaults they are members of. *)
let get_vaults t req =
  let u = current_user req in
  let member = if u.instance_role = Role.Owner then None else Some u.id in
  let*! vaults = Store.list_vaults ?member t.store in
  page req ~key:(fun (v : Store.vault) -> v.name) vault_json vaults

let vault_fields = [ "name"; "unmatched_host_policy"; "proposals_enabled" ]

let bool_field k j =
  match member k j with
  | `Bool b -> Ok (Some b)
  | `Null -> Ok None
  | _ -> Error (Printf.sprintf "%s must be a boolean" k)

let post_vaults t req =
  body_json req vault_fields (fun j ->
      let*? name = required "name" j in
      let*? policy = policy_field j in
      let*? proposals_enabled = bool_field "proposals_enabled" j in
      let*! v =
        Store.create_vault t.store ~created_by:(current_user req).id ~name
          ?proposals_enabled
          ~policy:(Option.value policy ~default:Decision.Deny)
      in
      json ~status:`Created (vault_json v))

let get_vault t req = vault_param t req (fun v -> json (vault_json v))

let patch_vault t req =
  vault_param t req @@ fun v ->
  body_json req vault_fields (fun j ->
      let*? name = field_string ~required:false "name" j in
      let*? policy = policy_field j in
      let*? proposals_enabled = bool_field "proposals_enabled" j in
      let*! v =
        Store.update_vault t.store ~vault_id:v.id ?name ?policy
          ?proposals_enabled ()
      in
      json (vault_json v))

let delete_vault t req =
  vault_param t req (fun v ->
      let*! () = Store.delete_vault t.store ~vault_id:v.id in
      no_content ())

(* Members of a vault. A user in a path is an ID or an email. *)

let member_json (m : Store.member) =
  `Assoc
    [
      ("user_id", str m.user_id);
      ("email", str m.email);
      ("role", str (Role.string_of_vault m.role));
      ("created_at", time m.created_at);
    ]

let user_param t req =
  let u = Dream.param req "user" in
  if String.contains u '@' then
    let+ r = Store.find_user_by_email t.store u in
    match r with
    | Ok (Some u) -> Ok u
    | Ok None -> Error (Store.Not_found "user")
    | Error e -> Error e
  else Store.get_user t.store u

let get_members t req =
  vault_param t req (fun v ->
      let*! ms = Store.list_members t.store ~vault_id:v.id in
      page req
        ~key:(fun (m : Store.member) -> String.lowercase_ascii m.email)
        member_json ms)

(* A user who is not a member is not found as a member, whether the email
   belongs to someone or not: a proxy cannot learn who has an account. *)
let get_member t req =
  vault_param t req (fun v ->
      let*! u =
        Lwt.map
          (function
            | Error (Store.Not_found _) -> Error (Store.Not_found "member")
            | r -> r)
          (user_param t req)
      in
      let*! ms = Store.list_members t.store ~vault_id:v.id in
      match List.find_opt (fun (m : Store.member) -> m.user_id = u.id) ms with
      | Some m -> json (member_json m)
      | None -> store_error (Store.Not_found "member"))

(* An owner may add themselves (join) or anyone; the vault's admins too. *)
let put_member t req =
  vault_param t req (fun v ->
      body_json req [ "role" ] (fun j ->
          let*? role = required "role" j in
          let*? role = Role.vault_of_string role in
          let*! u = user_param t req in
          let*! m =
            Store.set_member t.store ~vault_id:v.id ~user_id:u.id ~role
              ~created_by:(Some (current_user req).id)
          in
          json (member_json m)))

let delete_member t req =
  vault_param t req (fun v ->
      let*! u = user_param t req in
      let*! () =
        Store.remove_member t.store ~vault_id:v.id ~user_id:u.id ~now:(t.now ())
      in
      no_content ())

(* Credentials: values go in, never out. *)

let get_credentials t req =
  vault_param t req (fun v ->
      let details =
        match Dream.field req vault_field with
        | Some (_, Some r) -> Role.vault_at_least Role.Member r
        | _ -> false
      in
      let*! cs = Store.list_credentials t.store ~vault_id:v.id in
      page req
        ~key:(fun (c : Store.credential) -> c.key)
        (credential_json ~details) cs)

type oauth_input = {
  token_url : string;
  client_id : string;
  token_auth : string option;
  client_secret : string option;
  scopes : string option;
  refresh_token : string;
}

let oauth_fields =
  [
    "token_url";
    "client_id";
    "token_auth";
    "client_secret";
    "scopes";
    "refresh_token";
  ]

(* Empty optional fields are left out: a form sends them empty. *)
let nonempty = function Some "" -> None | x -> x

(* Checks the client of an OAuth credential, as the owner typed it. *)
let check_oauth_client ~key ~token_url ~client_id ~token_auth ~client_secret
    ~scopes =
  let module Oauth = Keystile_oauth.Oauth in
  let ( let* ) = Result.bind in
  let* _ =
    Result.map_error
      (fun e -> "credential key " ^ e)
      (Name.validate_credential_key key)
  in
  let* token_auth =
    match nonempty token_auth with
    | None -> Ok `None
    | Some s -> Oauth.token_auth_of_string s
  in
  let client_secret = nonempty client_secret
  and scopes = nonempty (Option.map String.trim scopes) in
  let* token_url = Oauth.check_token_url (String.trim token_url) in
  let* client_id =
    match String.trim client_id with
    | "" -> Error "client_id is required"
    | c -> Ok c
  in
  let* () = Oauth.check_client ~token_auth ~client_secret in
  Ok { Oauth.token_url; client_id; token_auth; client_secret; scopes }

(* Stores an OAuth credential with the tokens that its endpoint just gave.
   [refresh_token] is kept when the endpoint sent no new one. *)
let store_oauth_tokens t ?authorize_url ~vault_id ~key
    (client : Keystile_oauth.Oauth.client) ~refresh_token
    (tokens : Keystile_oauth.Oauth.tokens) =
  let seal context v = Crypto.seal t.dek ~context v in
  let now = t.now () in
  Store.set_oauth_credential ?authorize_url t.store ~vault_id ~key
    ~ciphertext:
      (seal (Store.credential_context ~vault_id ~key) tokens.access_token)
    ~client:
      {
        token_url = Uri.to_string client.token_url;
        client_id = client.client_id;
        token_auth = client.token_auth;
        scopes = client.scopes;
      }
    ~secrets:
      {
        client_secret =
          Option.map
            (seal (Store.client_secret_context ~vault_id ~key))
            client.client_secret;
        refresh_token =
          seal
            (Store.refresh_token_context ~vault_id ~key)
            (Option.value tokens.refresh_token ~default:refresh_token);
      }
    ~expires_at:
      (Option.bind tokens.expires_in (fun s ->
           Ptime.add_span now (Ptime.Span.of_int_s s)))

(* Checks an OAuth credential, refreshes its access token at once with the
   refresh token given (so that a wrong one is refused here, not on the first
   request), and stores what came back. The refresh token is asked for each
   time: none is kept from before, so that changing the token URL cannot send
   a stored secret to another endpoint. *)
let set_oauth_credential t ~(vault : Store.vault) ~key (i : oauth_input) =
  let module Oauth = Keystile_oauth.Oauth in
  match
    check_oauth_client ~key ~token_url:i.token_url ~client_id:i.client_id
      ~token_auth:i.token_auth ~client_secret:i.client_secret ~scopes:i.scopes
  with
  | Error m -> Lwt.return (Error (`Invalid m))
  | Ok _ when i.refresh_token = "" ->
      Lwt.return (Error (`Invalid "refresh_token is required"))
  | Ok client -> (
      let* r = Oauth.refresh t.oauth client ~refresh_token:i.refresh_token in
      match r with
      | Error f -> Lwt.return (Error (`Refresh (Oauth.failure_code f)))
      | Ok tokens ->
          let+ r =
            store_oauth_tokens t ~vault_id:vault.id ~key client
              ~refresh_token:i.refresh_token tokens
          in
          Result.map_error (fun e -> `Store e) r)

(* Connecting an OAuth credential: the owner's browser goes to the provider's
   authorization endpoint, with a state and a PKCE challenge, and comes back
   to /oauth/callback with a code, which is exchanged for tokens. Meanwhile
   the flow waits in the database, sealed with the data key under the hash of
   a key that only the browser's cookie holds, so that any server finishes it,
   once. See "OAuth credentials" in site/src/content/docs/how-it-works/oauth-credentials.md. *)

type connect_input = {
  authorize_url : string;
  connect_key : string;
  connect_token_url : string;
  connect_client_id : string;
  connect_token_auth : string option;
  connect_client_secret : string option;
  connect_scopes : string option;
}

let connect_lifetime = 600
let max_connect_flows = 20_000
let max_connect_flows_per_user = 10
let connect_context key_hash = "keystile:oauth_connect:" ^ key_hash

type connect_flow = {
  user_id : string;
  session_hash : string;  (** Of the UI session that started it. *)
  vault_id : string;
  vault_name : string;
  flow_key : string;  (** The credential's. *)
  client : Keystile_oauth.Oauth.client;
  flow_authorize_url : string;
  state : string;
  verifier : string;
}

let connect_flow_to_json f =
  let opt = function Some s -> `String s | None -> `Null in
  `Assoc
    [
      ("user_id", `String f.user_id);
      ("session_hash", `String f.session_hash);
      ("vault_id", `String f.vault_id);
      ("vault_name", `String f.vault_name);
      ("key", `String f.flow_key);
      ("authorize_url", `String f.flow_authorize_url);
      ("token_url", `String (Uri.to_string f.client.token_url));
      ("client_id", `String f.client.client_id);
      ( "token_auth",
        `String (Keystile_oauth.Oauth.string_of_token_auth f.client.token_auth)
      );
      ("client_secret", opt f.client.client_secret);
      ("scopes", opt f.client.scopes);
      ("state", `String f.state);
      ("verifier", `String f.verifier);
    ]

let connect_flow_of_json j =
  let open Yojson.Safe.Util in
  let s k = to_string (member k j) and o k = to_string_option (member k j) in
  match Keystile_oauth.Oauth.token_auth_of_string (s "token_auth") with
  | Error e -> Error e
  | Ok token_auth ->
      Ok
        {
          user_id = s "user_id";
          (* None in a flow of an older version: it is started again. *)
          session_hash = Option.value (o "session_hash") ~default:"";
          vault_id = s "vault_id";
          vault_name = s "vault_name";
          flow_key = s "key";
          flow_authorize_url = s "authorize_url";
          client =
            {
              token_url = Uri.of_string (s "token_url");
              client_id = s "client_id";
              token_auth;
              client_secret = o "client_secret";
              scopes = o "scopes";
            };
          state = s "state";
          verifier = s "verifier";
        }

(* Checks what the owner typed, keeps the flow, and gives the key for the
   browser's cookie and the provider's URL to send it to. *)
let connect_start t ~user_id ~session_hash ~(vault : Store.vault)
    (i : connect_input) =
  let module Oauth = Keystile_oauth.Oauth in
  match t.connect_callback with
  | None -> Lwt.return (Error (`Invalid "connecting needs --public-url"))
  | Some redirect_uri -> (
      match
        ( Oauth.check_authorize_url (String.trim i.authorize_url),
          check_oauth_client ~key:i.connect_key ~token_url:i.connect_token_url
            ~client_id:i.connect_client_id ~token_auth:i.connect_token_auth
            ~client_secret:i.connect_client_secret ~scopes:i.connect_scopes )
      with
      | Error m, _ | _, Error m -> Lwt.return (Error (`Invalid m))
      | Ok authorize_url, Ok client -> (
          let r () = Crypto.base64url (Crypto.random 32) in
          let cookie_key = r () in
          let f =
            {
              user_id;
              session_hash;
              vault_id = vault.id;
              vault_name = vault.name;
              flow_key = i.connect_key;
              client;
              flow_authorize_url = Uri.to_string authorize_url;
              state = r ();
              verifier = r ();
            }
          in
          let key_hash = Crypto.hash_token cookie_key in
          let now = t.now () in
          let expires_at =
            Option.get
              (Ptime.add_span now (Ptime.Span.of_int_s connect_lifetime))
          in
          let+ stored =
            Store.put_oauth_connect_flow t.store ~user_id ~key_hash
              ~ciphertext:
                (Crypto.seal t.dek ~context:(connect_context key_hash)
                   (Yojson.Safe.to_string (connect_flow_to_json f)))
              ~expires_at ~now ~max_flows_per_user:max_connect_flows_per_user
              ~max_flows:max_connect_flows
          in
          match stored with
          | Error e -> Error (`Store e)
          | Ok () ->
              Ok
                ( cookie_key,
                  Oauth.authorization_url ~authorize_url client ~redirect_uri
                    ~state:f.state ~verifier:f.verifier )))

(* The error codes of RFC 6749, section 4.1.2.1. Any other is "other": the
   provider's text may hold anything. *)
let authorization_errors =
  [
    "invalid_request";
    "unauthorized_client";
    "access_denied";
    "unsupported_response_type";
    "invalid_scope";
    "server_error";
    "temporarily_unavailable";
  ]

type connect_error =
  [ `No_flow  (** No cookie, or its flow expired or was used. *)
  | `State
  | `Provider of string  (** The provider's error code, from a fixed set. *)
  | `Exchange of string  (** {!Keystile_oauth.Oauth.failure_code}. *)
  | `No_refresh_token
  | `Gone  (** The user or the vault was removed meanwhile. *)
  | `Not_allowed  (** The user no longer has the member role on the vault. *)
  | `Store of Store.error ]

(* Takes the flow of the browser's cookie, checks the state, exchanges the
   code, and stores the credential. Gives the vault's name when a flow was
   found, so that the browser can go back to it. *)
let connect_finish t ~flow query :
    (string option * (string, connect_error) result) Lwt.t =
  let module Oauth = Keystile_oauth.Oauth in
  let q k = List.assoc_opt k query in
  match flow with
  | None -> Lwt.return (None, Error `No_flow)
  | Some cookie_key -> (
      let key_hash = Crypto.hash_token cookie_key in
      let* taken =
        Store.take_oauth_connect_flow t.store ~key_hash ~now:(t.now ())
      in
      let flow =
        match taken with
        | Error e -> Error (`Store e)
        | Ok None -> Error `No_flow
        | Ok (Some c) -> (
            match Crypto.open_ t.dek ~context:(connect_context key_hash) c with
            | Error e -> Error (`Store (Store.Db e))
            | Ok plain -> (
                match connect_flow_of_json (Yojson.Safe.from_string plain) with
                | Ok f -> Ok f
                | Error e -> Error (`Store (Store.Db e))
                | exception
                    (Yojson.Json_error e | Yojson.Safe.Util.Type_error (e, _))
                  ->
                    Error (`Store (Store.Db e))))
      in
      match flow with
      | Error e -> Lwt.return (None, Error e)
      | Ok f -> (
          let back = Some f.vault_name in
          let fail e = Lwt.return (back, Error e) in
          match (q "state", q "error", q "code") with
          | Some s, _, _ when not (Crypto.equal s f.state) -> fail `State
          | None, _, _ -> fail `State
          | _, Some e, _ ->
              fail
                (`Provider
                   (if List.mem e authorization_errors then e else "other"))
          | _, None, (None | Some "") -> fail (`Provider "invalid_request")
          | _, None, Some code -> (
              (* The user, their UI session, the vault and the role are read
                 again: any may have gone while the browser was at the
                 provider, and the write checks them once more. *)
              let check k =
                let* user = Store.get_user t.store f.user_id in
                let* vault = Store.get_vault t.store f.vault_name in
                match (user, vault) with
                | Ok u, Ok v when v.id = f.vault_id -> (
                    let* session =
                      Store.find_ui_session ~touch:false t.store
                        ~token_hash:f.session_hash ~now:(t.now ())
                    in
                    let* role =
                      Store.vault_role t.store ~vault_id:v.id ~user_id:u.id
                    in
                    match (session, role) with
                    | Error e, _ | _, Error e -> fail (`Store e)
                    | Ok (Some s), Ok (Some r)
                      when s.id = u.id && Role.vault_at_least Role.Member r ->
                        k u
                    | Ok (Some s), _ when s.id = u.id -> fail `Not_allowed
                    | Ok _, _ -> fail `No_flow)
                | Error (Store.Not_found _), _
                | _, Error (Store.Not_found _)
                | Ok _, Ok _ ->
                    fail `Gone
                | Error e, _ | _, Error e -> fail (`Store e)
              in
              rechecked ~otherwise:(fun () -> fail `Not_allowed) check
              @@ fun u ->
              let redirect_uri = Option.get t.connect_callback in
              let* r =
                Oauth.exchange_code t.oauth f.client ~code ~redirect_uri
                  ~verifier:f.verifier
              in
              match r with
              | Error e -> fail (`Exchange (Oauth.failure_code e))
              | Ok { refresh_token = None; _ } -> fail `No_refresh_token
              | Ok ({ refresh_token = Some refresh_token; _ } as tokens) -> (
                  (* Recorded as the user who started it: the session cookie
                     does not come back from the provider. *)
                  let* r =
                    Store.as_actor
                      ~access:
                        (Store.proven_by ~now:t.now (Ui_session f.session_hash))
                      (user_actor ~auth_kind:"ui_session" u) (fun () ->
                        Store.requiring
                          (Vault
                             {
                               vault_id = f.vault_id;
                               role = Role.Member;
                               owners = false;
                             })
                          (fun () ->
                            store_oauth_tokens t
                              ~authorize_url:f.flow_authorize_url
                              ~vault_id:f.vault_id ~key:f.flow_key f.client
                              ~refresh_token tokens))
                  in
                  match r with
                  | Ok () -> Lwt.return (back, Ok f.flow_key)
                  | Error e -> fail (`Store e)))))

(* Approving a proposal with an OAuth slot: the person entered the client
   secret and approved, and confirmed it was them (ADR 044); the browser goes
   to the provider. Unlike connecting from the credentials page, no cookie
   finds the flow: the provider's state does, once, so nothing that a page on
   another port of the same host could read leads to it. The callback keeps
   the code in a second flow, under a key that is only in the page it
   returns; the button of that page, with the UI session that approved,
   exchanges the code and approves in one transaction. See ADR 046. *)

let approval_finish_lifetime = 300

type approval_flow = {
  af_user_id : string;
  af_session_hash : string;
  af_csrf : string;
  af_vault_id : string;
  af_vault_name : string;
  af_proposal_id : string;
  af_version : string;
  af_values : (string * string) list;  (** Sealed as credential values. *)
  af_key : string;
  af_client : Keystile_oauth.Oauth.client;
  af_authorize_url : string;
  af_state : string;
  af_verifier : string;
  af_code : string option;
}

let approval_context ~stage key_hash =
  Printf.sprintf "keystile:proposal_connect:%s:%s" stage key_hash

let approval_flow_to_json f =
  let opt = function Some s -> `String s | None -> `Null in
  `Assoc
    [
      ("user_id", `String f.af_user_id);
      ("session_hash", `String f.af_session_hash);
      ("csrf", `String f.af_csrf);
      ("vault_id", `String f.af_vault_id);
      ("vault_name", `String f.af_vault_name);
      ("proposal_id", `String f.af_proposal_id);
      ("version", `String f.af_version);
      ( "values",
        `Assoc
          (List.map
             (fun (k, v) -> (k, `String (Base64.encode_string v)))
             f.af_values) );
      ("key", `String f.af_key);
      ("authorize_url", `String f.af_authorize_url);
      ("token_url", `String (Uri.to_string f.af_client.token_url));
      ("client_id", `String f.af_client.client_id);
      ( "token_auth",
        `String
          (Keystile_oauth.Oauth.string_of_token_auth f.af_client.token_auth) );
      ("client_secret", opt f.af_client.client_secret);
      ("scopes", opt f.af_client.scopes);
      ("state", `String f.af_state);
      ("verifier", `String f.af_verifier);
      ("code", opt f.af_code);
    ]

let approval_flow_of_json j =
  let open Yojson.Safe.Util in
  let s k = to_string (member k j) and o k = to_string_option (member k j) in
  match Keystile_oauth.Oauth.token_auth_of_string (s "token_auth") with
  | Error e -> Error e
  | Ok token_auth ->
      Ok
        {
          af_user_id = s "user_id";
          af_session_hash = s "session_hash";
          af_csrf = s "csrf";
          af_vault_id = s "vault_id";
          af_vault_name = s "vault_name";
          af_proposal_id = s "proposal_id";
          af_version = s "version";
          af_values =
            List.map
              (fun (k, v) -> (k, Base64.decode_exn (to_string v)))
              (to_assoc (member "values" j));
          af_key = s "key";
          af_authorize_url = s "authorize_url";
          af_client =
            {
              token_url = Uri.of_string (s "token_url");
              client_id = s "client_id";
              token_auth;
              client_secret = o "client_secret";
              scopes = o "scopes";
            };
          af_state = s "state";
          af_verifier = s "verifier";
          af_code = o "code";
        }

let put_approval_flow t ~stage ~key ~lifetime f =
  let key_hash = Crypto.hash_token key in
  let now = t.now () in
  Store.put_oauth_connect_flow t.store ~user_id:f.af_user_id ~key_hash
    ~ciphertext:
      (Crypto.seal t.dek
         ~context:(approval_context ~stage key_hash)
         (Yojson.Safe.to_string (approval_flow_to_json f)))
    ~expires_at:(Option.get (Ptime.add_span now (Ptime.Span.of_int_s lifetime)))
    ~now ~max_flows_per_user:max_connect_flows_per_user
    ~max_flows:max_connect_flows

(* [Ok None] when no flow of this stage waits under [key]. *)
let take_approval_flow t ~stage ~key =
  let key_hash = Crypto.hash_token key in
  let+ taken =
    Store.take_oauth_connect_flow t.store ~key_hash ~now:(t.now ())
  in
  match taken with
  | Error e -> Error (`Store e)
  | Ok None -> Ok None
  | Ok (Some c) -> (
      match
        Crypto.open_ t.dek ~context:(approval_context ~stage key_hash) c
      with
      (* A flow of another kind, under the same hash: there is none, as each
         key is random, but it is not this stage's either way. *)
      | Error _ -> Ok None
      | Ok plain -> (
          match approval_flow_of_json (Yojson.Safe.from_string plain) with
          | Ok f -> Ok (Some f)
          | Error e -> Error (`Store (Store.Db e))
          | exception
              ( Yojson.Json_error e
              | Yojson.Safe.Util.Type_error (e, _)
              | Invalid_argument e ) ->
              Error (`Store (Store.Db e))))

let approval_connect_start t ~user_id ~session_hash ~csrf ~(vault : Store.vault)
    ~proposal_id ~version ~values ~key (o : Store.slot_oauth) ~client_secret =
  let module Oauth = Keystile_oauth.Oauth in
  match t.connect_callback with
  | None -> Lwt.return (Error (`Invalid "connecting needs --public-url"))
  | Some redirect_uri -> (
      let c = Store.slot_client o in
      match
        ( Oauth.check_authorize_url o.authorize_url,
          check_oauth_client ~key ~token_url:c.token_url ~client_id:c.client_id
            ~token_auth:(Some (Oauth.string_of_token_auth c.token_auth))
            ~client_secret ~scopes:c.scopes )
      with
      | Error m, _ | _, Error m -> Lwt.return (Error (`Invalid m))
      | Ok authorize_url, Ok client -> (
          let r () = Crypto.base64url (Crypto.random 32) in
          let f =
            {
              af_user_id = user_id;
              af_session_hash = session_hash;
              af_csrf = csrf;
              af_vault_id = vault.id;
              af_vault_name = vault.name;
              af_proposal_id = proposal_id;
              af_version = version;
              af_values = values;
              af_key = key;
              af_client = client;
              af_authorize_url = o.authorize_url;
              af_state = r ();
              af_verifier = r ();
              af_code = None;
            }
          in
          let+ stored =
            put_approval_flow t ~stage:"state" ~key:f.af_state
              ~lifetime:connect_lifetime f
          in
          match stored with
          | Error e -> Error (`Store e)
          | Ok () ->
              Ok
                (Oauth.authorization_url ~authorize_url client ~redirect_uri
                   ~state:f.af_state ~verifier:f.af_verifier)))

type approval_back = { back_vault : string; back_proposal : string }

let approval_connect_callback t query =
  let q k = List.assoc_opt k query in
  match q "state" with
  | None | Some "" -> Lwt.return None
  | Some state -> (
      let* taken = take_approval_flow t ~stage:"state" ~key:state in
      match taken with
      | Ok None -> Lwt.return None
      | Error e -> Lwt.return (Some (None, Error e))
      | Ok (Some f) -> (
          let back =
            Some
              { back_vault = f.af_vault_name; back_proposal = f.af_proposal_id }
          in
          match (q "error", q "code") with
          | Some e, _ ->
              Lwt.return
                (Some
                   ( back,
                     Error
                       (`Provider
                          (if List.mem e authorization_errors then e
                           else "other")) ))
          | None, (None | Some "") ->
              Lwt.return (Some (back, Error (`Provider "invalid_request")))
          | None, Some code -> (
              let key = Crypto.base64url (Crypto.random 32) in
              let f = { f with af_code = Some code } in
              let+ r =
                put_approval_flow t ~stage:"finish" ~key
                  ~lifetime:approval_finish_lifetime f
              in
              match r with
              | Error e -> Some (back, Error (`Store e))
              | Ok () -> Some (back, Ok (key, f)))))

let approval_connect_finish t ~(user : Store.user) ~session_hash
    ~(vault : Store.vault) ~proposal_id key =
  let module Oauth = Keystile_oauth.Oauth in
  let* taken = take_approval_flow t ~stage:"finish" ~key in
  match taken with
  | Error e -> Lwt.return (Error e)
  | Ok None -> Lwt.return (Error `No_flow)
  | Ok (Some f)
    when f.af_user_id <> user.id
         || (not (Crypto.equal f.af_session_hash session_hash))
         || f.af_vault_id <> vault.id
         || f.af_proposal_id <> proposal_id ->
      Lwt.return (Error `No_flow)
  | Ok (Some f) -> (
      (* Read first, without writing: a proposal that changed, was decided or
         expired is not approved, and its code is not exchanged, so the
         provider keeps the grant for another try (some give a refresh token
         only once). The transaction checks again. *)
      let* view =
        Store.view_proposal t.store ~vault_id:vault.id f.af_proposal_id
          ~now:(t.now ())
      in
      match view with
      | Error e -> Lwt.return (Error (`Store e))
      | Ok view when view.version <> f.af_version ->
          Lwt.return (Ok (Store.Stale view))
      | Ok _ -> (
          let redirect_uri = Option.get t.connect_callback in
          let* r =
            Oauth.exchange_code t.oauth f.af_client
              ~code:(Option.value f.af_code ~default:"")
              ~redirect_uri ~verifier:f.af_verifier
          in
          match r with
          | Error e -> Lwt.return (Error (`Exchange (Oauth.failure_code e)))
          | Ok { refresh_token = None; _ } ->
              Lwt.return (Error `No_refresh_token)
          | Ok ({ refresh_token = Some refresh_token; _ } as tokens) -> (
              let seal context v = Crypto.seal t.dek ~context v in
              let vault_id = vault.id and key = f.af_key in
              let now = t.now () in
              let c = f.af_client in
              let oauth =
                {
                  Store.oauth_key = key;
                  oauth_ciphertext =
                    seal
                      (Store.credential_context ~vault_id ~key)
                      tokens.access_token;
                  oauth_client =
                    {
                      token_url = Uri.to_string c.token_url;
                      client_id = c.client_id;
                      token_auth = c.token_auth;
                      scopes = c.scopes;
                    };
                  oauth_secrets =
                    {
                      client_secret =
                        Option.map
                          (seal (Store.client_secret_context ~vault_id ~key))
                          c.client_secret;
                      refresh_token =
                        seal
                          (Store.refresh_token_context ~vault_id ~key)
                          refresh_token;
                    };
                  oauth_expires_at =
                    Option.bind tokens.expires_in (fun s ->
                        Ptime.add_span now (Ptime.Span.of_int_s s));
                  oauth_authorize_url = f.af_authorize_url;
                }
              in
              let+ r =
                Store.approve_proposal t.store ~oauth ~vault_id f.af_proposal_id
                  ~version:f.af_version ~values:f.af_values ~now
              in
              match r with Ok a -> Ok a | Error e -> Error (`Store e))))

let oauth_input j =
  let ( let* ) = Result.bind in
  let* () =
    match j with
    | `Assoc _ -> Json.only oauth_fields j
    | _ -> Error "oauth must be an object"
  in
  let opt k = field_string ~required:false k j in
  let* token_url = required "token_url" j in
  let* client_id = required "client_id" j in
  let* token_auth = opt "token_auth" in
  let* client_secret = opt "client_secret" in
  let* scopes = opt "scopes" in
  let* refresh_token = required "refresh_token" j in
  Ok { token_url; client_id; token_auth; client_secret; scopes; refresh_token }

let put_credential t req =
  vault_param t req (fun v ->
      body_json req [ "value"; "oauth" ] (fun j ->
          let key = Dream.param req "key" in
          match (member "value" j, member "oauth" j) with
          | `Null, `Null -> unprocessable "value or oauth is required"
          | ( ( `String _ | `Assoc _ | `List _ | `Bool _ | `Int _ | `Float _
              | `Intlit _ ),
              ( `String _ | `Assoc _ | `List _ | `Bool _ | `Int _ | `Float _
              | `Intlit _ ) ) ->
              unprocessable "give value or oauth, not both"
          | `Null, o -> (
              match oauth_input o with
              | Error m -> unprocessable m
              | Ok i -> (
                  let* r = set_oauth_credential t ~vault:v ~key i in
                  match r with
                  | Ok () -> no_content ()
                  | Error (`Invalid m) -> unprocessable m
                  | Error (`Store e) -> store_error e
                  | Error (`Refresh code) ->
                      error (`Status 422) "oauth_refresh_failed"
                        ("the token endpoint did not refresh: " ^ code)))
          | _, _ ->
              let*? value = required "value" j in
              let*? _ = Name.validate_credential_key key in
              let ciphertext =
                Crypto.seal t.dek
                  ~context:(Store.credential_context ~vault_id:v.id ~key)
                  value
              in
              let*! () =
                Store.set_credential t.store ~vault_id:v.id ~key ~ciphertext
              in
              no_content ()))

let delete_credential t req =
  vault_param t req (fun v ->
      let*! () =
        Store.delete_credential t.store ~vault_id:v.id
          ~key:(Dream.param req "key")
      in
      no_content ())

(* Services *)

let get_services t req =
  vault_param t req (fun v ->
      let*! ss = Store.list_services t.store ~vault_id:v.id in
      page req ~key:(fun (s : Store.service) -> s.service.name) service_json ss)

let post_services t req =
  vault_param t req (fun v ->
      body_json req Json.service_fields (fun j ->
          let*? s = Json.service_of_json j in
          let*! s = Store.create_service t.store ~vault_id:v.id s in
          json ~status:`Created (service_json s)))

let get_service t req =
  vault_param t req (fun v ->
      let*! s =
        Store.get_service t.store ~vault_id:v.id (Dream.param req "service")
      in
      json (service_json s))

let put_service t req =
  vault_param t req (fun v ->
      body_json req Json.service_fields (fun j ->
          let*? s = Json.service_of_json j in
          let*! s =
            Store.replace_service t.store ~vault_id:v.id
              (Dream.param req "service")
              s
          in
          json (service_json s)))

let delete_service t req =
  vault_param t req (fun v ->
      let*! () =
        Store.delete_service t.store ~vault_id:v.id (Dream.param req "service")
      in
      no_content ())

(* Request log *)

let query_time req k =
  match Dream.query req k with
  | None -> Ok None
  | Some s -> (
      match Ptime.of_rfc3339 s with
      | Ok (t, _, _) -> Ok (Some t)
      | Error _ -> Error (Printf.sprintf "%s must be an RFC 3339 time" k))

let query_int req k =
  match Dream.query req k with
  | None -> Ok None
  | Some s -> (
      match int_of_string_opt s with
      | Some i -> Ok (Some i)
      | None -> Error (Printf.sprintf "%s must be an integer" k))

let get_logs t req =
  vault_param t req (fun v ->
      let filter =
        let ( let* ) = Result.bind in
        let* since = query_time req "since" in
        let* until = query_time req "until" in
        let* status = query_int req "status" in
        let* before_id =
          match Dream.query req "cursor" with
          | None -> Ok None
          | Some c -> (
              match Option.bind (decode_cursor c) int_of_string_opt with
              | Some i -> Ok (Some i)
              | None -> Error "invalid cursor")
        in
        Ok
          {
            Store.service = Dream.query req "service";
            agent = Dream.query req "agent";
            label = Dream.query req "label";
            status;
            since;
            until;
            before_id;
            limit = limit req;
          }
      in
      match filter with
      | Error m -> bad_request m
      | Ok filter ->
          let*! logs = Store.list_logs t.store ~vault_id:v.id filter in
          let next =
            if List.length logs < filter.limit then `Null
            else
              match List.rev logs with
              | last :: _ -> `String (encode_cursor (string_of_int last.log_id))
              | [] -> `Null
          in
          json
            (`Assoc
               [
                 ("items", `List (List.map log_json logs)); ("next_cursor", next);
               ]))

(* The record of administrative changes *)

let audit_json (e : Store.audit_event) =
  `Assoc
    [
      ("id", str (string_of_int e.event_id));
      ("time", time e.event_time);
      ( "actor",
        `Assoc
          [
            ("kind", str e.actor.actor_kind);
            ("id", opt str e.actor.actor_id);
            ("label", str e.actor.actor_label);
          ] );
      ( "auth",
        `Assoc
          [ ("kind", str e.actor.auth_kind); ("id", opt str e.actor.auth_id) ]
      );
      ( "vault",
        match (e.event_vault_id, e.event_vault_name) with
        | None, None -> `Null
        | id, name -> `Assoc [ ("id", opt str id); ("name", opt str name) ] );
      ("action", str e.event_action);
      ( "target",
        `Assoc
          [
            ("kind", str e.event_target_kind);
            ("id", opt str e.event_target_id);
            ("name", opt str e.event_target_name);
          ] );
      ("proposal_id", opt str e.proposal_id);
      ("changes", e.event_changes);
    ]

let audit_query req ~vault_id ~viewer =
  let ( let* ) = Result.bind in
  let* since = query_time req "since" in
  let* until = query_time req "until" in
  let* before_id =
    match Dream.query req "cursor" with
    | None -> Ok None
    | Some c -> (
        match Option.bind (decode_cursor c) int_of_string_opt with
        | Some i -> Ok (Some i)
        | None -> Error "invalid cursor")
  in
  let* hide_refresh =
    match Dream.query req "hide_refresh" with
    | None | Some "false" -> Ok false
    | Some "true" -> Ok true
    | Some _ -> Error "hide_refresh must be true or false"
  in
  Ok
    {
      Store.audit_vault_id = vault_id;
      audit_actor = Dream.query req "actor";
      audit_action = Dream.query req "action";
      audit_target = Dream.query req "target";
      audit_since = since;
      audit_until = until;
      audit_before_id = before_id;
      audit_limit = limit req;
      audit_viewer = viewer;
      audit_hide_refresh = hide_refresh;
    }

let audit_page t req ~vault_id ~viewer =
  match audit_query req ~vault_id ~viewer with
  | Error m -> bad_request m
  | Ok filter ->
      let*! events = Store.list_audit t.store filter in
      let next =
        if List.length events < filter.audit_limit then `Null
        else
          match List.rev events with
          | last :: _ ->
              `String (encode_cursor (string_of_int last.Store.event_id))
          | [] -> `Null
      in
      json
        (`Assoc
           [
             ("items", `List (List.map audit_json events)); ("next_cursor", next);
           ])

(* An owner sees, of a vault it has not joined, only who changed what kind of
   thing when, as its pages show nothing inside it. *)
let get_audit t req =
  audit_page t req ~vault_id:None ~viewer:(Some (current_user req).id)

let get_vault_audit t req =
  vault_param t req (fun v ->
      audit_page t req ~vault_id:(Some v.id) ~viewer:None)

(* Agents and their access *)

(* Owners manage every agent; members, an agent whose vaults they are all
   members of, so that renaming or deleting it touches no vault of others. *)
let get_agents t req =
  let*! agents = Store.list_agents t.store in
  let user = current_user req in
  let* mine =
    Lwt_list.filter_s
      (fun (a : Store.agent) ->
        Lwt.map
          (function Ok b -> b | Error _ -> false)
          (Store.manages_agent t.store ~user ~agent_id:a.id))
      agents
  in
  page req ~key:(fun (a : Store.agent) -> a.name) agent_json mine

let managed_agent t req =
  let not_managed () =
    forbidden
      "you do not manage this agent: owners do, and so do users who are \
       members or admins of every vault it has access to; if it has access to \
       none, keystile members do"
  in
  rechecked
    ~only:(function Store.Lacks (Manages _) -> true | _ -> false)
    ~otherwise:not_managed
    (fun k ->
      let*! a = Store.get_agent t.store (Dream.param req "agent") in
      let*! ok =
        Store.manages_agent t.store ~user:(current_user req) ~agent_id:a.id
      in
      if ok then Store.requiring (Manages a.id) (fun () -> k a)
      else not_managed ())

let agent_fields = [ "name"; "description" ]

let post_agents t req =
  body_json req agent_fields (fun j ->
      let*? name = required "name" j in
      let*? description = field_string ~required:false "description" j in
      let*! a =
        Store.create_agent t.store ~name
          ~description:(Option.value description ~default:"")
      in
      json ~status:`Created (agent_json a))

let get_agent t req = managed_agent t req (fun a -> json (agent_json a))

let patch_agent t req =
  managed_agent t req @@ fun a ->
  body_json req agent_fields (fun j ->
      let*? name = field_string ~required:false "name" j in
      let*? description = field_string ~required:false "description" j in
      let*! a =
        Store.update_agent t.store ~agent_id:a.id ?name ?description ()
      in
      json (agent_json a))

let delete_agent t req =
  managed_agent t req @@ fun a ->
  let*! () = Store.delete_agent t.store ~agent_id:a.id in
  no_content ()

(* The caller's roles on vaults, by the vault's ID: what is inside a vault
   is shown only to its members, owners included. *)
let my_roles t req = Store.vault_roles t.store ~user_id:(current_user req).id
let in_mine roles vault_id = List.mem_assoc vault_id roles

let get_agent_vaults t req =
  managed_agent t req @@ fun a ->
  let*! vaults = Store.agent_vaults t.store ~agent_id:a.id in
  let*! roles = my_roles t req in
  let vaults =
    List.filter (fun (v : Store.vault) -> in_mine roles v.id) vaults
  in
  page req ~key:(fun (v : Store.vault) -> v.name) vault_json vaults

(* Giving access needs the agent to be one the caller manages, so that the
   caller still manages it afterwards; taking access away only narrows where
   the agent reaches, in a vault the caller is a member of. *)
let put_agent_vault t req =
  managed_agent t req @@ fun a ->
  vault_param t req (fun v ->
      let*! () = Store.grant t.store ~agent_id:a.id ~vault_id:v.id in
      no_content ())

let delete_agent_vault t req =
  let*! a = Store.get_agent t.store (Dream.param req "agent") in
  vault_param t req (fun v ->
      let*! () =
        Store.revoke_grant t.store ~agent_id:a.id ~vault_id:v.id ~now:(t.now ())
      in
      no_content ())

(* Proxy sessions *)

let session_json ~agents ~vaults (s : Store.session) =
  let name l id = Option.value (List.assoc_opt id l) ~default:"" in
  `Assoc
    [
      ("id", str s.id);
      ("agent", str (name agents s.agent_id));
      ("vault", str (name vaults s.vault_id));
      ("created_at", time s.created_at);
      ("expires_at", time s.expires_at);
      ("label", opt str s.label);
    ]

let ( let*% ) p f =
  let* r = p in
  match r with Ok x -> f x | Error resp -> Lwt.return resp

let lookup what get t name =
  match name with
  | None -> Lwt.return (Ok None)
  | Some n -> (
      let* r = get t.store n in
      match r with
      | Ok x -> Lwt.return (Ok (Some x))
      | Error e ->
          let* resp =
            match e with
            | Store.Not_found _ ->
                unprocessable (Printf.sprintf "no %s %s" what n)
            | e -> store_error e
          in
          Lwt.return (Error resp))

(* A vault named in a query or a body, that the caller is a member of; any
   other is unknown, as [no_vault] answers. *)
let my_vault t roles name =
  let* r = lookup "vault" Store.get_vault t name in
  match r with
  | Ok (Some (v : Store.vault)) when not (in_mine roles v.id) ->
      let+ resp = unprocessable ("no vault " ^ v.name) in
      Error resp
  | r -> Lwt.return r

let my_vault_named t req name =
  let* r = my_roles t req in
  match r with
  | Error e ->
      let+ resp = store_error e in
      Error resp
  | Ok roles -> my_vault t roles name

(* The vault named in a body, for a write there. *)
let in_my_vault t req name =
  let unknown () = unprocessable ("no vault " ^ name) in
  rechecked
    ~only:(function Store.Lacks (Vault _) -> true | _ -> false)
    ~otherwise:unknown
    (fun k ->
      let*% v = my_vault_named t req (Some name) in
      let v = Option.get v in
      Store.requiring
        (Vault { vault_id = v.id; role = Role.Proxy; owners = false })
        (fun () -> k v))

let get_sessions t req =
  let*! roles = my_roles t req in
  let*% agent = lookup "agent" Store.get_agent t (Dream.query req "agent") in
  let*% vault = my_vault t roles (Dream.query req "vault") in
  let*! sessions =
    Store.list_sessions t.store
      ?agent_id:(Option.map (fun (a : Store.agent) -> a.id) agent)
      ?vault_id:(Option.map (fun (v : Store.vault) -> v.id) vault)
      ~now:(t.now ()) ()
  in
  let sessions =
    List.filter (fun (s : Store.session) -> in_mine roles s.vault_id) sessions
  in
  let*! agents = Store.list_agents t.store in
  let*! vaults = Store.list_vaults t.store in
  let agents = List.map (fun (a : Store.agent) -> (a.id, a.name)) agents
  and vaults = List.map (fun (v : Store.vault) -> (v.id, v.name)) vaults in
  page req
    ~key:(fun (s : Store.session) -> s.id)
    (session_json ~agents ~vaults)
    sessions

let proxy_url t ~token ~vault =
  match t.proxy with
  | None -> `Null
  | Some (host, port) ->
      let host = if String.contains host ':' then "[" ^ host ^ "]" else host in
      `String (Printf.sprintf "http://%s:%s@%s:%d" token vault host port)

type session_target = {
  agent : string * string;  (** Its ID and its name. *)
  vault : string * string;
  maker : string option;  (** The user's ID. *)
}

(* A run token fixes the agent and the vault, by their IDs: the body may
   leave them out, but cannot name others. [k] gets what looks them up. *)
let session_target t req j k =
  match current_run req with
  | None ->
      let*? agent = required "agent" j in
      let*? vault = required "vault" j in
      k (fun go ->
          let*% a = lookup "agent" Store.get_agent t (Some agent) in
          let a = Option.get a in
          in_my_vault t req vault (fun (v : Store.vault) ->
              go
                {
                  agent = (a.id, a.name);
                  vault = (v.id, v.name);
                  maker = Some (current_user req).id;
                }))
  | Some (r : Store.run_token) ->
      let*? agent = field_string ~required:false "agent" j in
      let*? vault = field_string ~required:false "vault" j in
      let other given fixed =
        match given with Some g -> g <> fixed | None -> false
      in
      if other agent r.agent_name || other vault r.vault_name then
        forbidden
          (Printf.sprintf "this run token is for agent %s on vault %s"
             r.agent_name r.vault_name)
      else
        k (fun go ->
            (* The names as they are now: the vault's is in the proxy URL. A
               token that is gone by now is refused at the write. *)
            let*! now = run_token t req in
            let r = Option.value now ~default:r in
            go
              {
                agent = (r.agent_id, r.agent_name);
                vault = (r.vault_id, r.vault_name);
                maker = r.created_by;
              })

let post_sessions t req =
  body_json req [ "agent"; "vault"; "ttl_seconds"; "label" ] (fun j ->
      session_target t req j @@ fun look_up ->
      let*? ttl = field_int "ttl_seconds" j in
      let ttl = Option.value ttl ~default:default_ttl in
      let*? label = field_string ~required:false "label" j in
      let*? label =
        match label with
        | None -> Ok None
        | Some l ->
            Result.map Option.some
              (Result.map_error (fun e -> "label " ^ e) (Name.validate_label l))
      in
      if ttl < min_ttl || ttl > max_ttl then
        unprocessable
          (Printf.sprintf "ttl_seconds must be between %d and %d" min_ttl
             max_ttl)
      else
        look_up @@ fun { agent; vault; maker } ->
        let token = Crypto.new_token Crypto.Proxy_session in
        let now = t.now () in
        let expires_at =
          Option.get (Ptime.add_span now (Ptime.Span.of_int_s ttl))
        in
        let*! s =
          Store.create_session t.store ?label
            ~max_active:t.max_sessions_per_agent
            ?run_token_id:
              (Option.map (fun (r : Store.run_token) -> r.id) (current_run req))
            ~agent_id:(fst agent) ~vault_id:(fst vault)
            ~token_hash:(Crypto.hash_token token) ~created_by:maker ~now
            ~expires_at
        in
        match session_json ~agents:[ agent ] ~vaults:[ vault ] s with
        | `Assoc fields ->
            json ~status:`Created
              (`Assoc
                 (fields
                 @ [
                     ("token", str token);
                     ("proxy_url", proxy_url t ~token ~vault:(snd vault));
                   ]))
        | j -> json ~status:`Created j)

(* What a user made on a vault, or anything there for its admins and
   members: a proxy revokes only its own sessions and run tokens. *)
let may_revoke t req ~what ~vault_id ~created_by k =
  let u = current_user req in
  rechecked
    ~only:(function Store.Lacks (Revokes _) -> true | _ -> false)
    ~otherwise:access_changed
    (fun k ->
      let*! role = Store.vault_role t.store ~vault_id ~user_id:u.id in
      match role with
      | None -> store_error (Store.Not_found what)
      | Some role when not (Store.may_revoke role ~user_id:u.id ~created_by) ->
          forbidden "a proxy of the vault can revoke only what it made"
      | Some _ -> Store.requiring (Revokes { vault_id; created_by }) k)
    k

let delete_session t req =
  let id = Dream.param req "id" in
  let revoke ?run_token_id () =
    let*! () = Store.revoke_session ?run_token_id t.store id ~now:(t.now ()) in
    no_content ()
  in
  match current_run req with
  | Some r -> revoke ~run_token_id:r.id ()
  | None ->
      let*! s = Store.get_session t.store id in
      may_revoke t req ~what:"session" ~vault_id:s.vault_id
        ~created_by:s.created_by (fun () -> revoke ())

(* Run tokens *)

let run_token_json (r : Store.run_token) =
  `Assoc
    [
      ("id", str r.id);
      ("name", str r.name);
      ("agent", str r.agent_name);
      ("vault", str r.vault_name);
      ("created_at", time r.created_at);
      ("last_used_at", opt time r.last_used_at);
      ("expires_at", opt time r.expires_at);
    ]

let get_run_tokens t req =
  let*% agent = lookup "agent" Store.get_agent t (Dream.query req "agent") in
  let*! tokens =
    Store.list_run_tokens t.store
      ?agent_id:(Option.map (fun (a : Store.agent) -> a.id) agent)
      ()
  in
  let*! roles = my_roles t req in
  let tokens =
    List.filter (fun (r : Store.run_token) -> in_mine roles r.vault_id) tokens
  in
  page req
    ~key:(fun (r : Store.run_token) ->
      String.concat "\000" [ r.agent_name; r.name; r.id ])
    run_token_json tokens

let post_run_tokens t req =
  body_json req [ "name"; "agent"; "vault"; "expires_in_seconds" ] (fun j ->
      let*? name = required "name" j in
      let*? agent = required "agent" j in
      let*? vault = required "vault" j in
      let*? expires_at = field_expiry t j in
      if name = "" || String.length name > 100 then
        unprocessable "name must have 1 to 100 characters"
      else
        let*% a = lookup "agent" Store.get_agent t (Some agent) in
        let a = Option.get a in
        in_my_vault t req vault @@ fun v ->
        let token = Crypto.new_token Crypto.Run in
        let*! r =
          Store.create_run_token t.store ~name ~agent_id:a.id ~vault_id:v.id
            ~token_hash:(Crypto.hash_token token)
            ~created_by:(Some (current_user req).id) ~expires_at
        in
        match run_token_json r with
        | `Assoc fields ->
            json ~status:`Created (`Assoc (fields @ [ ("token", str token) ]))
        | j -> json ~status:`Created j)

let delete_run_token t req =
  let id = Dream.param req "id" in
  let*! tokens = Store.list_run_tokens t.store () in
  match List.find_opt (fun (r : Store.run_token) -> r.id = id) tokens with
  | None -> store_error (Store.Not_found "run token")
  | Some r ->
      may_revoke t req ~what:"run token" ~vault_id:r.vault_id
        ~created_by:r.created_by (fun () ->
          let*! () = Store.delete_run_token t.store id ~now:(t.now ()) in
          no_content ())

(* Agent tokens: only owners make, see and revoke them. *)

let agent_token_json (k : Store.agent_token) =
  `Assoc
    [
      ("id", str k.id);
      ("name", str k.name);
      ("agent", str k.agent_name);
      ("created_by", opt str k.created_by_email);
      ("created_at", time k.created_at);
      ("last_used_at", opt time k.last_used_at);
      ("expires_at", opt time k.expires_at);
    ]

let get_agent_tokens t req =
  let*! a = Store.get_agent t.store (Dream.param req "agent") in
  let*! tokens = Store.list_agent_tokens t.store ~agent_id:a.id () in
  page req
    ~key:(fun (k : Store.agent_token) -> k.name ^ "\000" ^ k.id)
    agent_token_json tokens

let post_agent_tokens t req =
  let*! a = Store.get_agent t.store (Dream.param req "agent") in
  body_json req [ "name"; "expires_in_seconds" ] (fun j ->
      let*? name = required "name" j in
      let*? expires_at = field_expiry t j in
      if name = "" || String.length name > Store.max_agent_token_name then
        unprocessable
          (Printf.sprintf "name must have 1 to %d characters"
             Store.max_agent_token_name)
      else
        let token = Crypto.new_token Crypto.Agent in
        let*! k =
          Store.create_agent_token t.store ~agent_id:a.id ~name
            ~token_hash:(Crypto.hash_token token)
            ~created_by:(current_user req).id ~expires_at
        in
        match agent_token_json k with
        | `Assoc fields ->
            json ~status:`Created (`Assoc (fields @ [ ("token", str token) ]))
        | j -> json ~status:`Created j)

let delete_agent_token t req =
  let*! a = Store.get_agent t.store (Dream.param req "agent") in
  let*! () =
    Store.delete_agent_token t.store ~agent_id:a.id (Dream.param req "id")
  in
  no_content ()

(* The session of an agent: its token, as a bearer or in Proxy-Authorization. *)
let get_session t req =
  let token =
    match bearer req with
    | Some tok -> Some tok
    | None -> (
        match Dream.header req "Proxy-Authorization" with
        | Some v -> (
            match String.index_opt v ' ' with
            | Some i -> (
                let scheme = String.lowercase_ascii (String.sub v 0 i) in
                let rest =
                  String.trim (String.sub v (i + 1) (String.length v - i - 1))
                in
                match scheme with
                | "bearer" -> Some rest
                | "basic" -> (
                    match Base64.decode rest with
                    | Ok d -> Some (List.hd (String.split_on_char ':' d))
                    | Error _ -> None)
                | _ -> None)
            | None -> None)
        | None -> None)
  in
  match token with
  | Some tok when Crypto.token_kind tok = Some Crypto.Proxy_session -> (
      let*! usable =
        Store.find_usable_session t.store ~token_hash:(Crypto.hash_token tok)
          ~now:(t.now ())
      in
      match usable with
      | None -> unauthorized "the session is not valid"
      | Some u ->
          let*! services = Store.list_services t.store ~vault_id:u.vault.id in
          let services =
            List.filter_map
              (fun (s : Store.service) ->
                let sv = s.service in
                if not sv.enabled then None
                else
                  Some
                    (`Assoc
                       [
                         ("name", str sv.name);
                         ("host", str (Host_pattern.to_string sv.rule.host));
                         ("port", opt (fun p -> `Int p) sv.rule.port);
                         ("path_prefix", opt str sv.rule.path_prefix);
                         ( "credential_keys",
                           `List (List.map str (Service.keys sv)) );
                       ]))
              services
          in
          json
            (`Assoc
               [
                 ("vault", str u.vault.name);
                 ("agent", str u.agent_name);
                 ("label", opt str u.label);
                 ( "unmatched_host_policy",
                   str (Decision.string_of_policy u.vault.policy) );
                 ("expires_at", time u.expires_at);
                 ("services", `List services);
                 ( "proposals_url",
                   match t.api_url with
                   | Some base when u.vault.proposals_enabled ->
                       str (base ^ "/api/v1/session/proposals")
                   | _ -> `Null );
               ]))
  | _ -> unauthorized "a session token is required"

(* Proposals *)

let slot_oauth_json (o : Store.slot_oauth) =
  `Assoc
    [
      ("authorize_url", str o.authorize_url);
      ("token_url", str o.token_url);
      ("client_id", str o.client_id);
      ( "token_auth",
        str (Keystile_oauth.Oauth.string_of_token_auth o.token_auth) );
      ("scopes", `List (List.map str o.scopes));
    ]

let slot_json (s : Store.slot) =
  `Assoc
    ([
       ("key", str s.key);
       ("description", opt str s.description);
       ("obtain_url", opt str s.obtain_url);
       ("obtain_instructions", opt str s.obtain_instructions);
     ]
    @
    match s.oauth with
    | None -> []
    | Some o -> [ ("oauth", slot_oauth_json o) ])

(* The page where a person decides: in the Web UI, for its members. *)
let proposal_url t ~vault (p : Store.proposal) =
  let path = Printf.sprintf "/vaults/%s/proposals/%s" vault p.id in
  match t.api_url with Some u -> u ^ path | None -> path

(* [for_agent]: what the agent that made it reads, without who decided. *)
let proposal_json t ?(for_agent = false) ~vault (p : Store.proposal) =
  `Assoc
    ([
       ("id", str p.id);
       ("vault", str vault);
       ("status", str (Store.string_of_proposal_status p.status));
       ("agent", str p.agent_name);
       ("session_label", opt str p.session_label);
       ("services", `List (List.map Json.service_to_json p.services));
       ("credentials", `List (List.map slot_json p.credentials));
       ("message", opt str p.message);
       ("created_at", time p.created_at);
       ("expires_at", time p.expires_at);
     ]
    @ (if for_agent then [] else [ ("decided_by", opt str p.decided_by) ])
    @ [
        ("decided_at", opt time p.decided_at);
        ("reason", opt str p.reason);
        ("url", str (proposal_url t ~vault p));
      ])

let max_message = 2000
let max_note = 2000

(* Unicode characters, for limits that a person reads against. *)
let chars s =
  let rec go i n =
    if i >= String.length s then n
    else go (i + Uchar.utf_decode_length (String.get_utf_8_uchar s i)) (n + 1)
  in
  go 0 0

(* Text from an agent: UTF-8, at most [max] characters. *)
let agent_text ~what ~max = function
  | None -> Ok None
  | Some s when not (String.is_valid_utf_8 s) -> Error (what ^ " must be UTF-8")
  | Some s when chars s > max ->
      Error (Printf.sprintf "%s has more than %d characters" what max)
  | Some "" -> Ok None
  | Some s -> Ok (Some s)

let slot_fields =
  [ "key"; "description"; "obtain_url"; "obtain_instructions"; "oauth" ]

let slot_oauth_fields =
  [ "authorize_url"; "token_url"; "client_id"; "token_auth"; "scopes" ]

(* What a provider takes as a scope (RFC 6749, section 3.3): printable ASCII
   but the space, the double quote and the backslash. *)
let scope_token s =
  s <> ""
  && String.for_all (fun c -> c > ' ' && c <= '~' && c <> '"' && c <> '\\') s

let max_scopes = 50

(* The client of an OAuth slot. Never a secret: the person who approves
   enters the client secret, and the provider gives the tokens. Both URLs are
   HTTPS, as when a person connects. *)
let slot_oauth_of_json j =
  let module Oauth = Keystile_oauth.Oauth in
  let ( let* ) = Result.bind in
  let* () =
    match j with
    | `Assoc kvs -> (
        match
          List.find_opt
            (fun k -> List.mem_assoc k kvs)
            [ "client_secret"; "refresh_token"; "access_token"; "value" ]
        with
        | Some k ->
            Error
              ("oauth takes no " ^ k
             ^ ": the person who approves the proposal enters the client \
                secret, and the provider gives the tokens")
        | None -> Json.only slot_oauth_fields j)
    | _ -> Error "oauth must be an object"
  in
  let text k =
    let* v = required k j in
    let* v = agent_text ~what:k ~max:max_note (Some (String.trim v)) in
    match v with Some v -> Ok v | None -> Error (k ^ " is required")
  in
  (* The approval page shows the hosts as they are: in ASCII, which a
     look-alike in another script cannot pass for. *)
  let ascii_host k u =
    match Uri.host u with
    | Some h
      when String.for_all
             (function
               | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '.' -> true
               | _ -> false)
             h ->
        Ok (Uri.with_host u (Some (String.lowercase_ascii h)))
    | _ ->
        Error
          (k
         ^ " must have a host in ASCII: letters, digits, hyphens and dots \
            (punycode for other scripts)")
  in
  let* authorize_url = text "authorize_url" in
  let* authorize_url = Oauth.check_authorize_url authorize_url in
  let* authorize_url = ascii_host "authorize_url" authorize_url in
  let* token_url = text "token_url" in
  let* token_url = Oauth.check_token_url token_url in
  let* token_url = ascii_host "token_url" token_url in
  let* client_id = text "client_id" in
  let* () =
    if String.exists (fun c -> c < ' ' || c = '\x7f') client_id then
      Error "client_id has a control character"
    else Ok ()
  in
  let* token_auth = field_string ~required:false "token_auth" j in
  let* token_auth =
    match token_auth with
    | None | Some "" -> Ok `None
    | Some s -> Oauth.token_auth_of_string s
  in
  let* scopes =
    match member "scopes" j with
    | `Null -> Ok []
    | `List l when List.length l > max_scopes ->
        Error (Printf.sprintf "scopes has more than %d scopes" max_scopes)
    | `List l ->
        List.fold_right
          (fun x acc ->
            let* acc = acc in
            match x with
            | `String s when scope_token s && String.length s <= 200 ->
                Ok (s :: acc)
            | _ ->
                Error
                  "scopes must be strings of printable ASCII, without spaces, \
                   quotes or backslashes")
          l (Ok [])
    | _ -> Error "scopes must be a list"
  in
  let* () =
    match List.sort_uniq compare scopes with
    | l when List.length l <> List.length scopes ->
        Error "scopes has a scope twice"
    | _ -> Ok ()
  in
  Ok
    {
      Store.authorize_url = Uri.to_string authorize_url;
      token_url = Uri.to_string token_url;
      client_id;
      token_auth;
      scopes;
    }

(* A slot names a credential that a person enters; the agent never gives the
   value, so a slot with one is refused before anything else. *)
let slot_of_json i j =
  let at m = Printf.sprintf "credentials[%d]: %s" i m in
  let ( let* ) r f = match r with Ok x -> f x | Error m -> Error (at m) in
  match j with
  | `Assoc kvs when List.mem_assoc "value" kvs ->
      Error
        (at
           "a slot takes no value: the person who approves the proposal enters \
            it")
  | `Assoc _ ->
      let* () = Json.only slot_fields j in
      let* key = required "key" j in
      let* key =
        Name.validate_credential_key key
        |> Result.map_error (fun e -> "key " ^ e)
      in
      let text k ~max =
        Result.bind (field_string ~required:false k j) (agent_text ~what:k ~max)
      in
      let* description = text "description" ~max:500 in
      let* obtain_url = text "obtain_url" ~max:max_note in
      let* obtain_instructions = text "obtain_instructions" ~max:max_note in
      let* oauth =
        match member "oauth" j with
        | `Null -> Ok None
        | o ->
            Result.map Option.some
              (Result.map_error (fun e -> "oauth: " ^ e) (slot_oauth_of_json o))
      in
      Ok { Store.key; description; obtain_url; obtain_instructions; oauth }
  | _ -> Error (at "must be an object")

let list_field k j f =
  match member k j with
  | `Null -> Ok []
  | `List l ->
      List.fold_right
        (fun (i, x) acc ->
          Result.bind acc (fun acc -> Result.map (fun y -> y :: acc) (f i x)))
        (List.mapi (fun i x -> (i, x)) l)
        (Ok [])
  | _ -> Error (k ^ " must be a list")

let duplicates what names =
  match
    List.find_opt (fun n -> List.length (List.filter (( = ) n) names) > 1) names
  with
  | Some n -> Error (Printf.sprintf "%s %s is listed twice" what n)
  | None -> Ok ()

(* What only a person sets on a service: whether it is enabled, and where
   placeholders are replaced, which can put a value where the agent reads it
   back. *)
let person_only_fields =
  [
    "enabled";
    "substitutions";
    "substitution_headers";
    "substitution_query_params";
  ]

let post_session_proposals t req =
  body_json req [ "services"; "credentials"; "message" ] (fun j ->
      let session = current_session req in
      let*? services =
        list_field "services" j (fun i s ->
            Result.map_error
              (Printf.sprintf "services[%d]: %s" i)
              (match
                 List.find_opt
                   (fun k ->
                     match s with `Assoc l -> List.mem_assoc k l | _ -> false)
                   person_only_fields
               with
              | Some k ->
                  Error
                    (k
                   ^ " cannot be proposed: a person sets it in the service form"
                    )
              | None -> Json.service_of_json s))
      in
      let*? credentials = list_field "credentials" j slot_of_json in
      let*? message = field_string ~required:false "message" j in
      let*? message = agent_text ~what:"message" ~max:max_message message in
      let*? () =
        duplicates "the service"
          (List.map (fun (s : Service.t) -> s.name) services)
      in
      let*? () =
        duplicates "the credential"
          (List.map (fun (s : Store.slot) -> s.key) credentials)
      in
      if services = [] && credentials = [] then
        unprocessable "a proposal needs a service or a credential"
      else
        let*! p =
          Store.create_proposal t.store ~session ~services ~credentials ~message
            ~now:(t.now ())
        in
        json ~status:`Created
          (proposal_json t ~for_agent:true ~vault:session.vault.name p))

let get_session_proposal t req =
  let session = current_session req in
  let*! p =
    Store.get_proposal t.store ~agent_id:session.agent_id
      ~vault_id:session.vault.id (Dream.param req "id") ~now:(t.now ())
  in
  json (proposal_json t ~for_agent:true ~vault:session.vault.name p)

let get_proposals t req =
  vault_param t req (fun v ->
      let*! ps = Store.list_proposals t.store ~vault_id:v.id ~now:(t.now ()) in
      let*? ps =
        match Dream.query req "status" with
        | None -> Ok ps
        | Some s -> (
            match
              List.find_opt
                (fun st -> Store.string_of_proposal_status st = s)
                [ Store.Pending; Approved; Rejected; Expired ]
            with
            | Some st ->
                Ok (List.filter (fun (p : Store.proposal) -> p.status = st) ps)
            | None -> Error ("unknown status: " ^ s))
      in
      (* Oldest first. *)
      page req
        ~key:(fun (p : Store.proposal) ->
          Ptime.to_rfc3339 ~frac_s:6 ~tz_offset_s:0 p.created_at ^ " " ^ p.id)
        (proposal_json t ~vault:v.name)
        ps)

let get_proposal t req =
  vault_param t req (fun v ->
      let*! p =
        Store.get_proposal t.store ~vault_id:v.id (Dream.param req "id")
          ~now:(t.now ())
      in
      json (proposal_json t ~vault:v.name p))

(* The service catalog *)

let get_catalog _t _req =
  json (`List (List.map Keystile_catalog.to_json Keystile_catalog.all))

(* Instance *)

(* The current master password is tried under the limits of the login, on a key
   of its own for each user, and a failure is recorded. *)
let change_master_password t req (u : Store.user) ~current ~next =
  let keys = Limiter.keys Master ~client:(Dream.client req) ~email:u.email in
  let failed reason e =
    let+ () = record_failed_reauth t ~user_id:u.id reason in
    Error e
  in
  match Master_key.check_password "new master password" next with
  | Error m -> Lwt.return (Error (`Other m))
  | Ok () when not (Limiter.reserve t.limiter ~now:(t.now ()) keys) ->
      failed "too_many_attempts" (`Too_many too_many_attempts)
  | Ok () -> (
      let* r = Master_key.change ~scrypt:t.scrypt t.store ~current ~next in
      match r with
      | Ok () ->
          Limiter.succeeded t.limiter keys;
          Lwt.return (Ok ())
      | Error ("wrong master password" as m) ->
          failed "wrong_master_password" (`Wrong m)
      | Error m -> Lwt.return (Error (`Other m)))

let put_master_password t req =
  body_json req [ "current"; "new" ] (fun j ->
      let*? current = required "current" j in
      let*? next = required "new" j in
      let* r = change_master_password t req (current_user req) ~current ~next in
      match r with
      | Ok () -> no_content ()
      | Error (`Too_many m) -> error `Too_Many_Requests "too_many_attempts" m
      | Error (`Wrong _) ->
          error `Forbidden "forbidden" "the current master password is wrong"
      | Error (`Other m) -> unprocessable m)

let settings_keys =
  [ "log_retention_days"; "log_max_rows_per_vault"; "audit_retention_days" ]

let settings_defaults =
  [
    ("log_retention_days", 7);
    ("log_max_rows_per_vault", 10_000);
    ("audit_retention_days", 365);
  ]

(* The allowed values of each setting, both ends included. *)
let settings_range = function
  | "audit_retention_days" -> (30, 3650)
  | _ -> (0, max_int)

let setting_error k =
  match settings_range k with
  | lo, hi when hi = max_int ->
      Printf.sprintf "%s must be an integer, %d or more" k lo
  | lo, hi -> Printf.sprintf "%s must be an integer from %d to %d" k lo hi

let get_settings t _req =
  let rec collect acc = function
    | [] -> Lwt.return (Ok (List.rev acc))
    | k :: rest -> (
        let* r = Store.get_setting t.store k in
        match r with
        | Error e -> Lwt.return (Error e)
        | Ok v ->
            let n =
              match Option.bind v int_of_string_opt with
              | Some n -> n
              | None -> List.assoc k settings_defaults
            in
            collect ((k, `Int n) :: acc) rest)
  in
  let*! fields = collect [] settings_keys in
  json (`Assoc fields)

let patch_settings t req =
  body_json req settings_keys (fun j ->
      let updates =
        List.filter_map
          (fun k ->
            match member k j with
            | `Null -> None
            | `Int n
              when fst (settings_range k) <= n && n <= snd (settings_range k) ->
                Some (Ok (k, n))
            | _ -> Some (Error (setting_error k)))
          settings_keys
      in
      match
        List.find_map (function Error e -> Some e | Ok _ -> None) updates
      with
      | Some e -> unprocessable e
      | None ->
          let*! () =
            Store.set_settings t.store
              (List.filter_map
                 (function
                   | Ok (k, n) -> Some (k, string_of_int n) | Error _ -> None)
                 updates)
          in
          get_settings t req)

let healthz t _req =
  let* r = Store.schema_version t.store in
  match r with
  | Ok _ -> json (`Assoc [ ("status", str "ok") ])
  | Error _ ->
      json ~status:`Service_Unavailable
        (`Assoc [ ("status", str "unavailable") ])

let ca_pem t _req =
  let*! ca = Store.get_ca t.store in
  match ca with
  | Some { cert_pem; _ } ->
      Dream.respond
        ~headers:[ ("Content-Type", "application/x-pem-file") ]
        cert_pem
  | None -> not_found "there is no CA"

(* Routes *)

let owners = Instance Role.Owner
let members : auth = Instance Role.Member
let users = Instance Role.No_access

(* The least role on the vault of the path. *)
let vault_admins = Vault { role = Role.Admin; owners = false }
let vault_members = Vault { role = Role.Member; owners = false }
let vault_proxies = Vault { role = Role.Proxy; owners = false }

(* The same, or any owner: owners see every vault's name, delete any vault,
   and add themselves to one. *)
let vault_proxies_or_owners = Vault { role = Role.Proxy; owners = true }
let vault_admins_or_owners = Vault { role = Role.Admin; owners = true }

(* What the handler of a write checks besides, by itself. *)
let managing auth = And_handler (auth, [ Store.An_agent ])
let in_a_vault auth = And_handler (auth, [ Store.A_vault ])
let revoking auth = And_handler (auth, [ Store.A_maker ])

let table =
  [
    (`GET, "/healthz", Public, healthz);
    (`GET, "/api/v1/ca.pem", Public, ca_pem);
    (`GET, "/api/v1/session", Public, get_session);
    (`GET, "/api/v1/catalog", User_or_agent, get_catalog);
    (`POST, "/api/v1/session/proposals", Agent, post_session_proposals);
    (`GET, "/api/v1/session/proposals/{id}", Agent, get_session_proposal);
    (`GET, "/api/v1/users", owners, get_users);
    (`POST, "/api/v1/users", owners, post_users);
    (`GET, "/api/v1/users/{id}", owners, get_user);
    (`PATCH, "/api/v1/users/{id}", owners, patch_user);
    (`DELETE, "/api/v1/users/{id}", owners, delete_user);
    ( `DELETE,
      "/api/v1/users/{id}/identities/{identity}",
      owners,
      delete_user_identity );
    (`POST, "/api/v1/users/{id}/link-urls", owners, post_link_urls);
    (`GET, "/api/v1/link-urls", owners, get_link_urls);
    (`DELETE, "/api/v1/link-urls/{id}", owners, delete_link_url);
    (`GET, "/api/v1/me/identities", users, get_my_identities);
    (`DELETE, "/api/v1/me/identities/{id}", users, delete_my_identity);
    (`PUT, "/api/v1/me/password", users, put_password);
    (`GET, "/api/v1/tokens", users, get_tokens);
    (`POST, "/api/v1/tokens", Public, post_tokens);
    (`DELETE, "/api/v1/tokens/{id}", users, delete_token);
    (`GET, "/api/v1/vaults", users, get_vaults);
    (`POST, "/api/v1/vaults", members, post_vaults);
    (`GET, "/api/v1/vaults/{vault}", vault_proxies_or_owners, get_vault);
    (`PATCH, "/api/v1/vaults/{vault}", vault_admins, patch_vault);
    (`DELETE, "/api/v1/vaults/{vault}", vault_admins_or_owners, delete_vault);
    (`GET, "/api/v1/vaults/{vault}/credentials", vault_proxies, get_credentials);
    ( `PUT,
      "/api/v1/vaults/{vault}/credentials/{key}",
      vault_members,
      put_credential );
    ( `DELETE,
      "/api/v1/vaults/{vault}/credentials/{key}",
      vault_members,
      delete_credential );
    (`GET, "/api/v1/vaults/{vault}/services", vault_proxies, get_services);
    (`POST, "/api/v1/vaults/{vault}/services", vault_members, post_services);
    ( `GET,
      "/api/v1/vaults/{vault}/services/{service}",
      vault_proxies,
      get_service );
    ( `PUT,
      "/api/v1/vaults/{vault}/services/{service}",
      vault_members,
      put_service );
    ( `DELETE,
      "/api/v1/vaults/{vault}/services/{service}",
      vault_members,
      delete_service );
    ( `GET,
      "/api/v1/vaults/{vault}/members",
      vault_proxies_or_owners,
      get_members );
    ( `GET,
      "/api/v1/vaults/{vault}/members/{user}",
      vault_proxies_or_owners,
      get_member );
    ( `PUT,
      "/api/v1/vaults/{vault}/members/{user}",
      vault_admins_or_owners,
      put_member );
    ( `DELETE,
      "/api/v1/vaults/{vault}/members/{user}",
      vault_admins_or_owners,
      delete_member );
    (`GET, "/api/v1/vaults/{vault}/logs", vault_proxies, get_logs);
    (`GET, "/api/v1/vaults/{vault}/audit", vault_admins, get_vault_audit);
    (`GET, "/api/v1/vaults/{vault}/proposals", vault_members, get_proposals);
    (`GET, "/api/v1/vaults/{vault}/proposals/{id}", vault_members, get_proposal);
    (`GET, "/api/v1/agents", members, get_agents);
    (`POST, "/api/v1/agents", members, post_agents);
    (`GET, "/api/v1/agents/{agent}", members, get_agent);
    (`PATCH, "/api/v1/agents/{agent}", managing members, patch_agent);
    (`DELETE, "/api/v1/agents/{agent}", managing members, delete_agent);
    (`GET, "/api/v1/agents/{agent}/vaults", members, get_agent_vaults);
    ( `PUT,
      "/api/v1/agents/{agent}/vaults/{vault}",
      managing vault_members,
      put_agent_vault );
    ( `DELETE,
      "/api/v1/agents/{agent}/vaults/{vault}",
      vault_members,
      delete_agent_vault );
    (`GET, "/api/v1/agents/{agent}/tokens", owners, get_agent_tokens);
    (`POST, "/api/v1/agents/{agent}/tokens", owners, post_agent_tokens);
    (`DELETE, "/api/v1/agents/{agent}/tokens/{id}", owners, delete_agent_token);
    (`GET, "/api/v1/sessions", users, get_sessions);
    (`POST, "/api/v1/sessions", in_a_vault Session, post_sessions);
    (`DELETE, "/api/v1/sessions/{id}", revoking Session, delete_session);
    (`GET, "/api/v1/run-tokens", users, get_run_tokens);
    (`POST, "/api/v1/run-tokens", in_a_vault users, post_run_tokens);
    (`DELETE, "/api/v1/run-tokens/{id}", revoking users, delete_run_token);
    (`PUT, "/api/v1/master-password", owners, put_master_password);
    (`GET, "/api/v1/settings", owners, get_settings);
    (`PATCH, "/api/v1/settings", owners, patch_settings);
    (`GET, "/api/v1/audit", owners, get_audit);
  ]

let method_name = function
  | `GET -> "GET"
  | `POST -> "POST"
  | `PUT -> "PUT"
  | `PATCH -> "PATCH"
  | `DELETE -> "DELETE"

let routes = List.map (fun (m, path, _, _) -> (method_name m, path)) table

let route_auth =
  List.map (fun (m, path, a, _) -> (method_name m, path, a)) table

(* {vault} in the table, :vault for Dream. *)
let dream_path path =
  String.split_on_char '/' path
  |> List.map (fun seg ->
      let n = String.length seg in
      if n >= 2 && seg.[0] = '{' && seg.[n - 1] = '}' then
        ":" ^ String.sub seg 1 (n - 2)
      else seg)
  |> String.concat "/"

let rec with_auth t auth h =
  match auth with
  | Public -> h
  | Instance need -> authenticate ~need:(Need_instance need) t h
  | Vault { role; owners } -> authenticate ~need:(Need_vault (role, owners)) t h
  | Session -> authenticate ~run:true ~need:(Need_instance Role.No_access) t h
  | User_or_agent -> user_or_agent t h
  | Agent -> agent_only t h
  (* A run token fixes the agent and the vault: there is no role to check. *)
  | And_handler (auth, expected) ->
      with_auth t auth (fun req ->
          if current_run req <> None then h req
          else Store.expecting expected (fun () -> h req))

let dream_routes t =
  List.map
    (fun (m, path, auth, h) ->
      let h = with_auth t auth (h t) in
      let path = dream_path path in
      match m with
      | `GET -> Dream.get path h
      | `POST -> Dream.post path h
      | `PUT -> Dream.put path h
      | `PATCH -> Dream.patch path h
      | `DELETE -> Dream.delete path h)
    table

(* Dream's router answers 404 with an empty body; give it the JSON form. *)
let json_not_found resp =
  if Dream.status resp = `Not_Found && Dream.header resp "Content-Type" = None
  then not_found "no such route"
  else Lwt.return resp

let handler t =
  let router = Dream.router (dream_routes t) in
  Body_limit.middleware @@ fun req -> Lwt.bind (router req) json_not_found
