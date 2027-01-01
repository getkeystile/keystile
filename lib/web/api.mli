(** The Web API: JSON under [/api/v1]. See "Web API" in [docs/architecture.md]
    and [docs/openapi.yaml]. *)

type reauth = {
  reauth_user : string;
  session_hash : string;  (** The hash of the UI session's token. *)
  csrf : string;
      (** The UI session's CSRF token, for the form of the page that the
          provider's callback returns, which has no session cookie. *)
  path : string;  (** The route of the action, a POST. *)
  form : (string * string) list;  (** Its fields, without the CSRF token. *)
  back : string;  (** The page the form was sent from. *)
  created : float;  (** Unix time. *)
  asked_provider : float option;
      (** When the browser was sent to the provider to log in again. *)
  confirmed : bool;  (** The provider has authenticated the user again. *)
}
(** An action of the Web UI that waits until the user confirms it is them. It
    holds the action's form, which may hold secrets, so it is only kept sealed
    with the data key, and never logged. *)

(** What a login with the OpenID Connect provider is for. *)
type intent =
  | Log_in  (** Logging in to the Web UI. *)
  | Link of {
      user_id : string;
      link_url : string option;
      session_hash : string option;
    }
      (** Linking the identity to a user: with a link URL (its ID), or from the
          user's account page, in the UI session with this hash. *)
  | Reauth of reauth
      (** Confirming an action (and, waiting in the same table without the
          provider, an action that waits for the password). *)

type oidc = {
  client : intent Keystile_oidc.Oidc.t;
  name : string;  (** The provider's name on the login page. *)
  create_users : Keystile_oidc.Oidc.required_claim option;
      (** Create a [no-access] user at the first login of an identity linked to
          no user, when its ID token has this claim. *)
}

val oidc_flows :
  ?max_flows:int ->
  Keystile_store.Store.t ->
  Keystile_crypto.Crypto.key ->
  intent Keystile_oidc.Oidc.flows
(** OpenID Connect logins that wait for the provider, in the database, so that
    any server on it can finish them: sealed with the data key, under the hash
    of the cookie's key. At most [max_flows] (20,000) wait at once. *)

type t = {
  store : Keystile_store.Store.t;
  dek : Keystile_crypto.Crypto.key;
  proxy : (string * int) option;
      (** Where agents reach the proxy, for the proxy URL of new sessions. *)
  scrypt : Keystile_crypto.Crypto.scrypt_params;
      (** For password hashes and the master password. *)
  now : unit -> Ptime.t;
  limiter : Limiter.t;
  secure_cookies : bool;
      (** Mark the Web UI's cookie [Secure] even when keystile itself does not
          serve TLS: a TLS reverse proxy is in front. *)
  oidc : oidc option;  (** Logging in with an OpenID Connect provider. *)
  password_login : bool;
      (** Logging in with a password, in the Web UI and with HTTP Basic for
          [POST /api/v1/tokens]. *)
  max_sessions_per_agent : int;
      (** How many active sessions one agent may have; one more is refused with
          [409]. *)
  oauth : Keystile_oauth.Oauth.http;
      (** Reaches token endpoints, to refresh an OAuth credential when it is
          set, and to exchange the code when it is connected. *)
  connect_callback : Uri.t option;
      (** [<public URL>/oauth/callback], where providers send the browser back
          when an OAuth credential is connected; [None] turns connecting off. *)
  api_url : string option;
      (** Where agents and people reach the Web API and the Web UI, without a
          trailing [/]: the links of proposals. *)
}

type oauth_input = {
  token_url : string;
  client_id : string;
  token_auth : string option;  (** [none] when absent. *)
  client_secret : string option;
  scopes : string option;
  refresh_token : string;
}
(** An OAuth credential as the owner gives it. Empty optional fields count as
    absent. *)

val set_oauth_credential :
  t ->
  vault:Keystile_store.Store.vault ->
  key:string ->
  oauth_input ->
  ( unit,
    [ `Invalid of string
    | `Refresh of string
    | `Store of Keystile_store.Store.error ] )
  result
  Lwt.t
(** Checks the fields, refreshes the access token at the token endpoint with the
    refresh token given, and stores the credential. [`Refresh] carries the code
    of {!Keystile_oauth.Oauth.failure_code}. *)

type connect_input = {
  authorize_url : string;
  connect_key : string;
  connect_token_url : string;
  connect_client_id : string;
  connect_token_auth : string option;
  connect_client_secret : string option;
  connect_scopes : string option;
}
(** An OAuth credential to connect, as the owner gives it: as {!oauth_input},
    with the provider's authorization URL instead of a refresh token. *)

val connect_lifetime : int
(** 10 minutes: how long a connection waits for the browser to come back. *)

val connect_start :
  t ->
  user_id:string ->
  session_hash:string ->
  vault:Keystile_store.Store.vault ->
  connect_input ->
  ( string * Uri.t,
    [ `Invalid of string | `Store of Keystile_store.Store.error ] )
  result
  Lwt.t
(** Checks the fields and keeps the connection in the database, sealed with the
    data key under the hash of a new key. Gives that key, for the browser's
    cookie, and the URL of the provider to send the browser to. *)

type connect_error =
  [ `No_flow  (** No key, or its connection expired or was used. *)
  | `State  (** The state is missing or not the connection's. *)
  | `Provider of string
    (** The provider's [error], if one of RFC 6749's, else [other]. *)
  | `Exchange of string
    (** The token endpoint refused the code: a
        {!Keystile_oauth.Oauth.failure_code}. *)
  | `No_refresh_token  (** The token endpoint gave no refresh token. *)
  | `Gone  (** The user or the vault was removed meanwhile. *)
  | `Not_allowed  (** The user no longer has the member role on the vault. *)
  | `Store of Keystile_store.Store.error ]

val connect_finish :
  t ->
  flow:string option ->
  (string * string) list ->
  (string option * (string, connect_error) result) Lwt.t
(** Takes the connection of the key [flow] from the browser's cookie, once,
    checks the state of the callback's query, exchanges its code with the PKCE
    verifier, and stores the credential, with its authorization URL. Gives the
    vault's name when the connection was found, and the credential's key. *)

val approval_finish_lifetime : int
(** 5 minutes: how long the page after the provider waits for its button. *)

type approval_flow = {
  af_user_id : string;
  af_session_hash : string;  (** Of the UI session that approved. *)
  af_csrf : string;  (** That session's, for the page after the provider. *)
  af_vault_id : string;
  af_vault_name : string;
  af_proposal_id : string;
  af_version : string;  (** Of the approval page. *)
  af_values : (string * string) list;
      (** The values of the other slots, sealed as credential values. *)
  af_key : string;  (** The OAuth slot's. *)
  af_client : Keystile_oauth.Oauth.client;
  af_authorize_url : string;
  af_state : string;
  af_verifier : string;
  af_code : string option;  (** Once the provider gave it. *)
}
(** Approving a proposal with an OAuth slot, while the browser is at the
    provider. *)

val approval_connect_start :
  t ->
  user_id:string ->
  session_hash:string ->
  csrf:string ->
  vault:Keystile_store.Store.vault ->
  proposal_id:string ->
  version:string ->
  values:(string * string) list ->
  key:string ->
  Keystile_store.Store.slot_oauth ->
  client_secret:string option ->
  (Uri.t, [ `Invalid of string | `Store of Keystile_store.Store.error ]) result
  Lwt.t
(** Checks the slot's client with [client_secret], and keeps the approval in the
    database, sealed with the data key under the hash of the provider's state,
    for {!connect_lifetime}. Gives the URL of the provider. No cookie holds
    anything of it. *)

type approval_back = { back_vault : string; back_proposal : string }

val approval_connect_callback :
  t ->
  (string * string) list ->
  (approval_back option * (string * approval_flow, connect_error) result) option
  Lwt.t
(** [None] when no approval waits for the state of the callback's query: the
    callback is then a connection from the credentials page. Else takes the
    approval, once, and keeps it with the provider's code under a new key, for
    {!approval_finish_lifetime}: gives that key, for the page only. *)

val approval_connect_finish :
  t ->
  user:Keystile_store.Store.user ->
  session_hash:string ->
  vault:Keystile_store.Store.vault ->
  proposal_id:string ->
  string ->
  (Keystile_store.Store.approval, connect_error) result Lwt.t
(** Takes the approval of the key, once; it must be for this user, this UI
    session, this vault and this proposal ([`No_flow] otherwise). Exchanges the
    code, and approves the proposal with the OAuth credential in one transaction
    ({!Keystile_store.Store.approve_proposal}): nothing is written when the
    exchange fails or the proposal changed. *)

val handler : t -> Dream.handler
(** The routes of the API, [/healthz] included. *)

val dream_routes : t -> Dream.route list
(** The same routes, to combine with the Web UI. *)

val json_not_found : Dream.response -> Dream.response Lwt.t
(** Gives Dream's empty 404 the JSON form of an error. *)

val user_actor :
  ?auth_id:string ->
  auth_kind:string ->
  Keystile_store.Store.user ->
  Keystile_store.Store.actor
(** The user as the actor of the writes of a request. *)

val rechecked :
  ?only:(Keystile_store.Store.refusal -> bool) ->
  otherwise:(unit -> 'b Lwt.t) ->
  (('a -> 'b Lwt.t) -> 'b Lwt.t) ->
  ('a -> 'b Lwt.t) ->
  'b Lwt.t
(** [rechecked check k] is [check k], where [check] checks a request and goes on
    with [k]. When the store refuses a write in [k]
    ({!Keystile_store.Store.Refused}, of those that [only] takes), [check] runs
    again and answers as it would have without the access; [otherwise] answers
    if it now lets the request through. *)

val password_proof : Keystile_store.Store.user -> Keystile_store.Store.proof
(** The password that {!password_user} just checked. *)

val password_changed : Keystile_store.Store.refusal -> bool
(** The refusal is of {!password_proof}. *)

val change_password :
  t ->
  Keystile_store.Store.user ->
  keep_hash:string option ->
  string ->
  (int, [> `Store of Keystile_store.Store.error | `Wrong ]) result Lwt.t
(** Sets the new password of the user that {!password_user} gave, as
    {!Keystile_store.Store.change_password} does. [`Wrong] when the password
    changed after it was checked. *)

val password_user :
  t ->
  Dream.request ->
  email:string ->
  password:string ->
  ( Keystile_store.Store.user,
    [ `Too_many of string | `Store of Keystile_store.Store.error | `Wrong ] )
  result
  Lwt.t
(** Checks a user's email and password, with the limits of {!Limiter} on failed
    attempts, in {!Scrypt_slot}. An unknown email takes as long as a wrong
    password. *)

val hash_password : t -> string -> string Lwt.t
(** {!Keystile_crypto.Crypto.hash_password}, in {!Scrypt_slot}. *)

val record_failed_reauth : t -> user_id:string -> string -> unit Lwt.t
(** {!Keystile_store.Store.record_failed_reauth} with the reason. An error of
    the store is only logged. *)

val change_master_password :
  t ->
  Dream.request ->
  Keystile_store.Store.user ->
  current:string ->
  next:string ->
  (unit, [ `Too_many of string | `Wrong of string | `Other of string ]) result
  Lwt.t
(** {!Master_key.change} by the user, with the limits of {!Limiter} on failed
    attempts, counted apart from the user's logins. Records [`Too_many] and
    [`Wrong] with {!record_failed_reauth}. A new password that is too short is
    [`Other], and no attempt. *)

val new_link_url :
  t ->
  created_by:string ->
  Keystile_store.Store.user ->
  ( string * Keystile_store.Store.link_url,
    [ `No_provider | `Store of Keystile_store.Store.error ] )
  result
  Lwt.t
(** A one-time URL, valid for 24 hours, that links the identity of whoever opens
    it to the user: [<public URL>/oidc/link#<code>], and what is stored of it.
*)

val routes : (string * string) list
(** Every route as a method in upper case and a path with [{param}], as in
    [docs/openapi.yaml]. *)

(** Who may call a route. *)
type auth =
  | Public  (** Anyone, without a token. *)
  | Session
      (** Any user's API token, or a run token for its own agent, vault and
          sessions. The handler checks the user's role on the vault. *)
  | User_or_agent
      (** Any user's API token, or an agent's session token. A run token gets
          403. *)
  | Agent
      (** An agent's session token, for its own vault. A user's API token or a
          run token gets 403. *)
  | Instance of Keystile_core.Role.instance
      (** An API token of a user with this role on the instance, or a higher
          one. Others get 403, and a run token too. *)
  | Vault of { role : Keystile_core.Role.vault; owners : bool }
      (** An API token of a member of the vault in the path with this role or a
          higher one, or with [owners], of any owner. A member with a lower role
          gets 403; anyone else 404, as for a vault that does not exist. *)
  | And_handler of auth * Keystile_store.Store.expected list
      (** The same, and the handler checks more by itself: a write that these
          needs are not around fails ({!Keystile_store.Store.expecting}). A run
          token has no needs. *)

val route_auth : (string * string * auth) list
(** The routes of {!routes}, with who may call them. *)

val with_auth : t -> auth -> Dream.handler -> Dream.handler
(** The handler of a route, for those who may call it. *)

(** {1 Expiries} *)

val expires_after : t -> int -> Ptime.t option
(** The time this many seconds from now. [None] if they are not 1 or more, or
    end after the year 9999, the last that a time can have: the caller refuses
    them, and does not take [None] for "no expiry". *)

(** {1 Sessions} *)

val min_ttl : int
(** 5 minutes. *)

val max_ttl : int
(** 7 days. *)

val default_ttl : int
(** 24 hours. *)

val chars : string -> int
(** The Unicode characters of UTF-8 text, for limits that a person reads
    against. *)
