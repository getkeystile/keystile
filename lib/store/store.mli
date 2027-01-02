(** The database: SQLite or PostgreSQL through caqti. See "Data model" in
    [site/src/content/docs/how-it-works/data-model.md] and "Storage" in
    [docs/architecture.md].

    Values are stored as the caller gives them: credential values arrive sealed
    (see {!Keystile_crypto.Crypto.seal}) and tokens arrive hashed. *)

open Keystile_core

type error =
  | Not_found of string
  | Conflict of string  (** A uniqueness or reference rule (409). *)
  | Invalid of string  (** The input does not fit the state (422). *)
  | Forbidden of string
      (** The user who made a session or a run token is not a member of its
          vault (403). *)
  | Db of string  (** Anything else from the database. *)

val error_message : error -> string

type 'a r = ('a, error) result Lwt.t
type t

val open_file : string -> t r
(** Opens (and creates, with mode 0600) the database file, turns on foreign keys
    and WAL, and applies the migrations. *)

val open_read_only : string -> t r
(** Opens an existing database file read-only: no migrations and no change of
    the journal mode. It does not change the database, but SQLite may create the
    [-wal] and [-shm] files next to it. For [keystile doctor], which must not
    upgrade the database under a running server. *)

val open_url : Uri.t -> t r
(** Opens a PostgreSQL database from a [postgresql://] or [postgres://] URL, and
    applies the migrations; servers that start together apply them one after the
    other. Write transactions take an advisory lock, so that they run one at a
    time, as on SQLite. Errors do not contain the URL's password. *)

val open_url_read_only : Uri.t -> t r
(** Like {!open_url}, without migrations, on connections whose transactions are
    read-only. For [keystile doctor]. *)

val in_transaction :
  t -> (Caqti_lwt.connection -> ('a, Caqti_error.t) result Lwt.t) -> 'a r
(** Runs SQL in a write transaction, as the store's own writes are: for tests.
*)

(** {1 The record of administrative changes}

    Every write below records what it changed, in the same transaction, as the
    actor of {!as_actor} ({!system} without one), and, with an actor, logs one
    line once it is committed. Records keep names and settings, never values of
    credentials or tokens. *)

type actor = {
  actor_kind : string;  (** [user], [agent] or [system]. *)
  actor_id : string option;
  actor_label : string;  (** The user's email, the agent's name. *)
  auth_kind : string;
      (** [api_token], [run_token], [ui_session], [password], [oidc] or
          [system]. *)
  auth_id : string option;  (** The API token's or the run token's ID. *)
}

val system : actor

(** {2 Whom a write is made for}

    A request is checked when it arrives, and by each write below again, in its
    transaction and before it changes anything: what the request showed
    ({!proof}) and what it needs ({!need}). When either no longer holds, it
    writes and records nothing, and raises {!Refused}. See ADR 052. *)

type proof =
  | Api_token of string  (** Its ID. *)
  | Ui_session of string  (** The hash of its token. *)
  | Password of { user_id : string; hash : string }
      (** The hash that the password was checked against. *)
  | Identity of { user_id : string; issuer : string; subject : string }
  | Run_token of string  (** Its ID. *)
  | Session of string  (** An agent's proxy session: its ID. *)

type need =
  | Instance of Role.instance  (** This role on the instance, or more. *)
  | Vault of { vault_id : string; role : Role.vault; owners : bool }
      (** This role on the vault, or more; with [owners], any owner too. *)
  | Manages of string  (** {!manages_agent}, by the agent's ID. *)
  | Revokes of { vault_id : string; created_by : string option }
      (** To revoke a session or a run token of the vault: its members, and of
          its proxies, only [created_by]. *)

val may_revoke :
  Role.vault -> user_id:string -> created_by:string option -> bool
(** {!Revokes}, for a member with this role. *)

type refusal = No_proof of proof | Lacks of need

exception Refused of refusal

type access

val proven_by : now:(unit -> Ptime.t) -> proof -> access
(** The writes check the proof, and the needs that {!requiring} adds. Expiries
    are compared with [now]. *)

val unchecked : access
(** For a write that checks all it relies on by itself, such as
    {!create_oidc_user} and {!redeem_link_url}. *)

val as_actor : access:access -> actor -> (unit -> 'a) -> 'a
(** Runs the function with the writes in it made by [actor], and checked as
    [access] says. *)

val requiring : need -> (unit -> 'a) -> 'a
(** Inside {!as_actor}: the writes in the function check this need too. *)

val proving : proof -> (unit -> 'a) -> 'a
(** Inside {!as_actor}: the writes in the function check this proof too. *)

type expected =
  | A_vault  (** A {!Vault}. *)
  | An_agent  (** A {!Manages}. *)
  | A_maker  (** A {!Revokes}. *)

val expecting : expected list -> (unit -> 'a) -> 'a
(** Inside {!as_actor}: a write in the function that no {!requiring} of each
    kind is around raises [Invalid_argument], and writes nothing. For a handler
    that checks a role by itself, so that the need cannot be left out. *)

val is_postgres_url : Uri.t -> bool
(** The scheme is [postgresql] or [postgres]. *)

val redacted_url : Uri.t -> string
(** The URL with *** for its password (in the user information, or the
    [password] or [sslpassword] parameter), to show or log. *)

val close : t -> unit Lwt.t
val schema_version : t -> int r

val latest_schema_version : int
(** The schema version that {!open_file} migrates to. *)

val new_id : unit -> string
(** A random UUID (version 4). *)

(** {1 Master key and CA} *)

type master_key = {
  kdf : string;
  kdf_params : string;
  salt : string;
  wrapped_dek : string;
}

val get_master_key : t -> master_key option r

val set_master_key : t -> master_key -> unit r
(** Writes the key, or replaces it, whatever it was. *)

val replace_master_key : t -> old:master_key -> master_key -> bool r
(** For a new master password: [false], and nothing is written, when the key is
    no longer [old]. *)

val create_master_key : t -> master_key -> bool r
(** Writes the key if there is none, in one statement. [false] when there is one
    already: of [keystile init]s run at once, only one writes. *)

type ca = { cert_pem : string; key_ciphertext : string }

val get_ca : t -> ca option r
val set_ca : t -> ca -> unit r

(** {1 Users and their tokens} *)

type user = {
  id : string;
  email : string;
  password_hash : string;
  instance_role : Role.instance;
  created_at : Ptime.t;
}

val create_user :
  t ->
  email:string ->
  password_hash:string ->
  instance_role:Role.instance ->
  user r

val get_user : t -> string -> user r
val find_user_by_email : t -> string -> user option r
val list_users : t -> user list r

val delete_user : t -> string -> unit r
(** Refuses to delete the last owner. Revokes the active sessions that the user
    made and deletes their run tokens, agent tokens and unused link URLs, in the
    same transaction. *)

val set_instance_role : t -> string -> Role.instance -> user r
(** By ID. Refuses to take the owner role from the last owner. A user who stops
    being an owner loses the agent tokens and the unused link URLs that they
    made, in the same transaction. *)

val change_password :
  t -> user_id:string -> keep_hash:string option -> string -> int r
(** Sets the password's hash, ends the user's UI sessions but the one of
    [keep_hash], and deletes the unused link URLs that the user made, in one
    transaction. Gives how many of those had not expired. *)

val record_failed_reauth : t -> user_id:string -> reason:string -> unit r
(** Records [user.reauth_fail] with [reason]: a user did not confirm a sensitive
    action, such as with a wrong password. Changes nothing else, and is not
    checked as the other writes are. *)

val create_ui_session :
  t -> user_id:string -> token_hash:string -> expires_at:Ptime.t -> unit r

val find_ui_session :
  ?idle_since:Ptime.t ->
  ?touch:bool ->
  t ->
  token_hash:string ->
  now:Ptime.t ->
  user option r
(** The user of a UI session that has not expired, and was seen after
    [idle_since] if it is given; marks it as seen unless [touch] is [false] (for
    requests that the page makes by itself, such as polling). *)

val delete_ui_session : t -> token_hash:string -> unit r

(** {2 Identities at an OpenID Connect provider} *)

type identity = {
  id : string;
  user_id : string;
  issuer : string;
  subject : string;
  email : string option;  (** As the provider gave it when linked. *)
  created_at : Ptime.t;
  last_login_at : Ptime.t option;
}

val link_identity :
  t ->
  user_id:string ->
  issuer:string ->
  subject:string ->
  email:string option ->
  identity r
(** A conflict if the identity is linked already, to this user or another. *)

val login_identity :
  t -> issuer:string -> subject:string -> now:Ptime.t -> user option r
(** The user linked to an identity, marking the login. *)

val create_oidc_user :
  t ->
  id:string ->
  email:string ->
  password_hash:string ->
  issuer:string ->
  subject:string ->
  identity_email:string option ->
  now:Ptime.t ->
  [ `Created of user | `Existing of user ] r
(** For an identity linked to no user: creates a user with the ID [id] and the
    instance role [no-access], links the identity to it, and marks the login, in
    one transaction that records [user.create] (with [via] [oidc]) and
    [identity.link]. When the identity is linked already (another login of it
    won), marks the login and gives that user. A conflict if [email] is another
    user's: users are never matched by email. *)

val list_identities : ?user_id:string -> t -> identity list r
(** Of one user, or of all, oldest first. *)

val delete_identity :
  ?keep_hash:string -> t -> user_id:string -> string -> unit r
(** Unlinks an identity of the user, ends the user's UI sessions but the one of
    [keep_hash], and deletes the unused link URLs that the user made, in one
    transaction. *)

type link_url = {
  id : string;
  user_id : string;
  email : string;  (** The user's. *)
  created_by_email : string;  (** The owner who made it. *)
  created_at : Ptime.t;
  expires_at : Ptime.t;
}

val create_link_url :
  t ->
  user_id:string ->
  token_hash:string ->
  created_by:string ->
  expires_at:Ptime.t ->
  link_url r

val find_link_url : t -> token_hash:string -> now:Ptime.t -> link_url option r
(** One that has not expired, and whose maker is still an owner. *)

val list_link_urls : ?user_id:string -> t -> now:Ptime.t -> link_url list r
(** Those that {!find_link_url} would find, for one user or for all, oldest
    first. *)

val delete_link_url : ?user_id:string -> t -> now:Ptime.t -> string -> unit r
(** Revokes it: the row is deleted. [Not_found] if {!find_link_url} would not
    find the URL, or if it is not for [user_id]. *)

val count_link_urls : t -> now:Ptime.t -> (string * int) list r
(** How many unused ones that have not expired each user made, by the user's ID.
*)

val redeem_link_url :
  t ->
  id:string ->
  now:Ptime.t ->
  issuer:string ->
  subject:string ->
  email:string option ->
  identity r
(** Links the identity to the URL's user and deletes the URL, in one
    transaction. [Not_found] if {!find_link_url} would not find the URL. *)

type api_token = {
  id : string;
  user_id : string;
  name : string;
  created_at : Ptime.t;
  last_used_at : Ptime.t option;
  expires_at : Ptime.t option;
}

val create_api_token :
  t ->
  user_id:string ->
  name:string ->
  token_hash:string ->
  expires_at:Ptime.t option ->
  api_token r

val list_api_tokens : t -> user_id:string -> api_token list r

val delete_api_token : t -> user_id:string -> string -> unit r
(** Revokes an API token of the user, and deletes the unused link URLs that the
    user made, in one transaction. *)

val find_api_token :
  t -> token_hash:string -> now:Ptime.t -> (user * string) option r
(** The user of an API token that has not expired, and the token's ID; records
    its use. *)

(** {1 Vaults} *)

type vault = {
  id : string;
  name : string;
  policy : Decision.policy;
  created_at : Ptime.t;
  updated_at : Ptime.t;
  proposals_enabled : bool;  (** Whether agents may send proposals. *)
}

val create_vault :
  ?created_by:string ->
  ?proposals_enabled:bool ->
  t ->
  name:string ->
  policy:Decision.policy ->
  vault r
(** [created_by], a user's ID, becomes the vault's admin. Proposals are on
    unless [proposals_enabled] is [false]. *)

val list_vaults : ?member:string -> t -> vault list r
(** All, or those that the user with the ID [member] is a member of. *)

val get_vault : t -> string -> vault r
(** By name. *)

(** {2 Members}

    A user's role on a vault. Owners need one to see inside a vault, as other
    users do. *)

type member = {
  user_id : string;
  email : string;
  role : Role.vault;
  created_at : Ptime.t;
}

val vault_role : t -> vault_id:string -> user_id:string -> Role.vault option r

val vault_roles : t -> user_id:string -> (string * Role.vault) list r
(** The IDs of the vaults that the user is a member of, with the role. *)

val list_members : t -> vault_id:string -> member list r

val set_member :
  t ->
  vault_id:string ->
  user_id:string ->
  role:Role.vault ->
  created_by:string option ->
  member r
(** Adds the user to the vault, or changes the role. [Not_found] for an unknown
    user. *)

val remove_member :
  t -> vault_id:string -> user_id:string -> now:Ptime.t -> unit r
(** Also revokes the active sessions that the user made on the vault and deletes
    the run tokens that they made there, in the same transaction. *)

val update_vault :
  t ->
  vault_id:string ->
  ?name:string ->
  ?policy:Decision.policy ->
  ?proposals_enabled:bool ->
  unit ->
  vault r

val delete_vault : t -> vault_id:string -> unit r

(** {1 Credentials} *)

type token_auth = [ `None | `Basic | `Post ]

type oauth_client = {
  token_url : string;
  client_id : string;
  token_auth : token_auth;
  scopes : string option;
}

type oauth_info = {
  client : oauth_client;
  expires_at : Ptime.t option;  (** Of the access token, if known. *)
  last_refreshed_at : Ptime.t option;
  last_error : string option;
      (** A short code such as [HTTP 400 invalid_grant], never what the token
          endpoint sent. *)
  last_error_at : Ptime.t option;
  stopped : bool;
      (** The endpoint rejected the refresh: the proxy no longer asks it until
          the owner sets the credential again. *)
  authorize_url : string option;
      (** The provider's authorization endpoint, for a credential that was
          connected rather than pasted. *)
}

type credential = {
  key : string;
  oauth : oauth_info option;  (** For an OAuth credential. *)
  created_at : Ptime.t;
  updated_at : Ptime.t;
      (** When the owner last set it: refreshing does not change it. *)
}

val list_credentials : t -> vault_id:string -> credential list r

val set_credential :
  t -> vault_id:string -> key:string -> ciphertext:string -> unit r
(** Creates or replaces, as a static credential. *)

type oauth_secrets = {
  client_secret : string option;  (** Sealed with {!client_secret_context}. *)
  refresh_token : string;  (** Sealed with {!refresh_token_context}. *)
}

val set_oauth_credential :
  ?refreshed_at:Ptime.t ->
  ?authorize_url:string ->
  t ->
  vault_id:string ->
  key:string ->
  ciphertext:string ->
  client:oauth_client ->
  secrets:oauth_secrets ->
  expires_at:Ptime.t option ->
  unit r
(** Creates or replaces, as an OAuth credential whose access token was just
    refreshed: [ciphertext] is the access token, sealed as a credential value.
    It starts a new generation, so that a refresh that began before cannot
    write. [refreshed_at] is when the access token was got, now by default.
    [authorize_url] is kept for a credential that was connected. *)

(** {2 Refreshing}

    A refresh takes a lease on the credential with {!take_refresh_lease}, asks
    the token endpoint without holding a transaction, and ends with
    {!finish_refresh} or {!fail_refresh}. These two change the row only at the
    generation that it read, and raise it; so does setting the credential again.
    The lease does not raise it: of two servers, only one refreshes if it ends
    before the lease runs out, and a write that comes after another one, or
    after the owner set the credential again, changes nothing. *)

type oauth_refresh = {
  credential_id : string;
  client : oauth_client;
  secrets : oauth_secrets;
  expires_at : Ptime.t option;
  last_refreshed_at : Ptime.t option;
      (** When the access token was got, so that its lifetime is known. *)
  generation : int;
  lease_until : Ptime.t option;
  stopped : bool;
  last_error_at : Ptime.t option;
}

val get_oauth_refresh :
  t -> vault_id:string -> key:string -> oauth_refresh option r
(** [None] for a static credential, or none. *)

val take_refresh_lease :
  t ->
  credential_id:string ->
  generation:int ->
  now:Ptime.t ->
  until:Ptime.t ->
  bool r
(** [true] if the credential is still at [generation], is not stopped, and no
    lease runs at [now]: the lease then runs [until]. *)

val finish_refresh :
  t ->
  credential_id:string ->
  generation:int ->
  ciphertext:string ->
  refresh_token:string option ->
  expires_at:Ptime.t option ->
  now:Ptime.t ->
  bool r
(** Writes the new access token (sealed as a credential value), and the new
    refresh token if the endpoint gave one, if the credential is still at
    [generation]; ends the lease and clears the last error. [false] if it was
    not at [generation]. The credential's [updated_at] does not change. *)

val fail_refresh :
  t ->
  credential_id:string ->
  generation:int ->
  error:string ->
  stop:bool ->
  retry_at:Ptime.t option ->
  now:Ptime.t ->
  bool r
(** Records a failed refresh, if the credential is still at [generation]. The
    lease runs on to [retry_at], so that no server asks the endpoint before
    then; [stop] stops refreshing until the owner sets the credential again. *)

val get_credential_ciphertext :
  t -> vault_id:string -> key:string -> string option r

val delete_credential : t -> vault_id:string -> key:string -> unit r
(** [Conflict] while a service uses it. *)

val credential_context : vault_id:string -> key:string -> string
(** The associated data to seal a credential value with. *)

val refresh_token_context : vault_id:string -> key:string -> string
(** The associated data to seal an OAuth credential's refresh token with. *)

val client_secret_context : vault_id:string -> key:string -> string
(** The associated data to seal an OAuth credential's client secret with. *)

(** {1 Services} *)

type service = {
  id : string;
  vault_id : string;
  service : Service.t;
  created_at : Ptime.t;
  updated_at : Ptime.t;
}

val list_services : t -> vault_id:string -> service list r
(** The services of a vault, by name. A row that does not decode is logged and
    left out; [keystile doctor] reports it. *)

val proxy_services : t -> vault_id:string -> Service.t list r
(** The services that the proxy matches: those of {!list_services}, and for each
    row that does not decode, a disabled service with its host, port and path
    prefix, so that a request it would take is refused rather than sent with a
    less specific service's credentials. *)

val get_service : t -> vault_id:string -> string -> service r

val create_service : t -> vault_id:string -> Service.t -> service r
(** [Invalid] if a credential that it uses does not exist; [Conflict] if the
    name or the rule is taken. *)

val replace_service : t -> vault_id:string -> string -> Service.t -> service r
(** Replaces the service with the given name (which may be renamed). *)

val delete_service : t -> vault_id:string -> string -> unit r

(** {1 Agents and their access} *)

type agent = {
  id : string;
  name : string;
  description : string;
  created_at : Ptime.t;
  updated_at : Ptime.t;
}

val create_agent : t -> name:string -> description:string -> agent r
val list_agents : t -> agent list r
val get_agent : t -> string -> agent r

val update_agent :
  t -> agent_id:string -> ?name:string -> ?description:string -> unit -> agent r

val delete_agent : t -> agent_id:string -> unit r
val grant : t -> agent_id:string -> vault_id:string -> unit r

val revoke_grant :
  t -> agent_id:string -> vault_id:string -> now:Ptime.t -> unit r
(** Also deletes the run tokens of the agent on the vault and revokes its active
    sessions there, in the same transaction. *)

val agent_vaults : t -> agent_id:string -> vault list r

val manages_agent : t -> user:user -> agent_id:string -> bool r
(** Whether the user may see, rename and delete the agent: an owner any agent;
    another user an agent whose vaults all have the user as a member or an
    admin, and a user with the [member] role on the instance also an agent
    without access. *)

(** {1 Proxy sessions} *)

type session = {
  id : string;
  agent_id : string;
  vault_id : string;
  created_by : string option;
  created_at : Ptime.t;
  expires_at : Ptime.t;
  revoked_at : Ptime.t option;
  label : string option;  (** Set by whoever creates it, such as a job's ID. *)
}

val max_active_sessions : int
(** The default of [max_active]. *)

val create_session :
  ?run_token_id:string ->
  ?label:string ->
  ?max_active:int ->
  t ->
  agent_id:string ->
  vault_id:string ->
  token_hash:string ->
  created_by:string option ->
  now:Ptime.t ->
  expires_at:Ptime.t ->
  session r
(** [Invalid] if the agent has no access to the vault; [Conflict] if it has
    [max_active] active sessions. [run_token_id] is the run token that makes the
    session, if any. *)

val list_sessions :
  t ->
  ?agent_id:string ->
  ?vault_id:string ->
  now:Ptime.t ->
  unit ->
  session list r
(** Active sessions. *)

val get_session : t -> string -> session r
(** By ID, active or not. *)

val revoke_session :
  ?run_token_id:string -> t -> string -> now:Ptime.t -> unit r
(** With [run_token_id], only a session that this run token made; another one is
    [Not_found]. *)

type usable = {
  session_id : string;
  agent_id : string;
  agent_name : string;
  vault : vault;
  expires_at : Ptime.t;
  label : string option;
}

val find_usable_session :
  t -> token_hash:string -> now:Ptime.t -> usable option r
(** A session that is not expired or revoked and whose agent still has access to
    its vault: [Usable] in [spec/Keystile.tla]. *)

(** {1 Run tokens}

    A run token can only create the sessions of one agent on one vault, and
    revoke the sessions that it made: [keystile run] uses it, so that the agent
    it runs cannot read a token that does more. *)

type run_token = {
  id : string;
  name : string;
  agent_id : string;
  agent_name : string;
  vault_id : string;
  vault_name : string;
  created_by : string option;
  created_at : Ptime.t;
  last_used_at : Ptime.t option;
  expires_at : Ptime.t option;
}

val create_run_token :
  t ->
  name:string ->
  agent_id:string ->
  vault_id:string ->
  token_hash:string ->
  created_by:string option ->
  expires_at:Ptime.t option ->
  run_token r
(** [Invalid] if the agent has no access to the vault. *)

val list_run_tokens : t -> ?agent_id:string -> unit -> run_token list r

val delete_run_token : t -> ?agent_id:string -> string -> now:Ptime.t -> unit r
(** Also revokes the active sessions that the token made. With [agent_id], only
    a token of that agent. *)

val find_run_token : t -> token_hash:string -> now:Ptime.t -> run_token option r
(** A run token that has not expired; records its use. *)

(** {1 Agent tokens}

    An agent's token for the proxy, on every vault that the agent has access to:
    the proxy URL names the vault, and the access is checked on every request.
    Only an owner makes one, and it works only while that user is an owner. *)

type agent_token = {
  id : string;
  agent_id : string;
  agent_name : string;
  name : string;
  created_by : string option;
  created_by_email : string option;  (** The owner who made it. *)
  created_at : Ptime.t;
  last_used_at : Ptime.t option;
  expires_at : Ptime.t option;  (** [None]: it does not expire. *)
}

val max_agent_token_name : int

val create_agent_token :
  t ->
  agent_id:string ->
  name:string ->
  token_hash:string ->
  created_by:string ->
  expires_at:Ptime.t option ->
  agent_token r
(** [Forbidden] if [created_by] is not an owner, read in the transaction that
    writes it; [Invalid] for an empty name or one that is too long. *)

val list_agent_tokens : t -> ?agent_id:string -> unit -> agent_token list r

val delete_agent_token : t -> agent_id:string -> string -> unit r
(** Revokes it: the row is deleted. [Not_found] unless it is [agent_id]'s. *)

type agent_use = {
  token_id : string;
  token_name : string;
  agent_id : string;
  agent_name : string;
  vault : vault;
  last_used_at : Ptime.t option;
}

val find_agent_use :
  t -> token_hash:string -> vault:string -> now:Ptime.t -> agent_use option r
(** The agent token of [token_hash] on the vault named [vault], if it has not
    expired, its maker is an owner and its agent has access to the vault. Every
    other case is [None], in one query, so that the answer does not tell a vault
    that does not exist from one without access. *)

val touch_agent_token : t -> agent_use -> now:Ptime.t -> unit r
(** Sets [last_used_at] when it is older than 10 minutes. *)

(** {1 Request log} *)

type log_entry = {
  log_id : int;
  time : Ptime.t;
  vault_id : string;
  agent_name : string;
  session_id : string option;
  session_label : string option;  (** The session's label when it was used. *)
  meth : string;
  scheme : string;
  host : string;
  port : int;
  path : string;
  service_name : string option;
  decision : string;  (** [injected], [passthrough], [denied] or [error]. *)
  credential_keys : string list;
  status : int;
  upstream_status : int option;
  error : string option;
  duration_ms : int;
  request_bytes : int;
  response_bytes : int;
  agent_token_id : string option;
      (** The agent token that the request came with, if not a session. *)
  agent_token_name : string option;  (** Its name when it was used. *)
}

val log_text : string -> string
(** [s] with each byte that is not part of valid UTF-8, and each 0x00, written
    as [%XX]. The text columns of the request log hold this, on both databases.
*)

val insert_log : t -> log_entry -> unit r
(** [log_id] is ignored. [meth], [host], [path], [error], [session_label] and
    [service_name] go through {!log_text}. *)

type log_filter = {
  service : string option;
  agent : string option;
  label : string option;  (** The session's label. *)
  status : int option;
  since : Ptime.t option;
  until : Ptime.t option;
  before_id : int option;  (** For paging, newest first. *)
  limit : int;
}

val default_filter : log_filter
val list_logs : t -> vault_id:string -> log_filter -> log_entry list r

val trim_logs : t -> older_than:Ptime.t -> max_rows_per_vault:int -> unit r
(** Deletes rows older than [older_than], and the oldest rows of each vault
    beyond [max_rows_per_vault] (0: no limit). *)

(** {1 Reading the record} *)

type audit_event = {
  event_id : int;
  event_time : Ptime.t;
  actor : actor;
  event_vault_id : string option;
  event_vault_name : string option;
  event_action : string;
  event_target_kind : string;
  event_target_id : string option;
  event_target_name : string option;
  proposal_id : string option;
  event_changes : Yojson.Safe.t;
}

type audit_filter = {
  audit_vault_id : string option;
  audit_actor : string option;  (** An ID, an email or an agent's name. *)
  audit_action : string option;
  audit_target : string option;  (** An ID or a name. *)
  audit_since : Ptime.t option;
  audit_until : Ptime.t option;
  audit_before_id : int option;
  audit_limit : int;
  audit_viewer : string option;
      (** A user's ID. The rows about what is inside a vault the user is not a
          member of (services, credentials, access, sessions, run tokens and
          proposals) come with only the time, the actor, the action, the vault
          and the target's kind, and [audit_target] does not match them. Once
          the vault is deleted, its rows are shown in full. *)
  audit_hide_refresh : bool;
      (** Leave out the [credential.refresh] rows, which keystile writes on
          every automatic refresh of an OAuth credential. The
          [credential.refresh_stop] rows stay. *)
}

val audit_filter : audit_filter
(** No filter, 100 rows, the refreshes included. *)

val list_audit : t -> audit_filter -> audit_event list r
(** Newest first. *)

val trim_audit : t -> older_than:Ptime.t -> unit r

(** {1 Proposals}

    What an agent asks a person to set up in its vault: services, and slots for
    credentials whose values the person enters. A proposal holds no value. It is
    applied only when a person approves it in the Web UI. See "Proposals" in
    [site/src/content/docs/how-it-works/proposals.md]. *)

type slot_oauth = {
  authorize_url : string;
  token_url : string;
  client_id : string;
  token_auth : token_auth;
  scopes : string list;
}
(** The client of an OAuth credential that a person connects on approval: no
    secret, which the person enters. *)

type slot = {
  key : string;
  description : string option;
  obtain_url : string option;  (** Shown as text, never as a link. *)
  obtain_instructions : string option;
  oauth : slot_oauth option;
      (** For an OAuth credential, connected through its provider. *)
}

val slot_client : slot_oauth -> oauth_client
(** The scopes are joined with spaces, [None] for none. *)

type proposal_status = Pending | Approved | Rejected | Expired

val string_of_proposal_status : proposal_status -> string

type proposal = {
  id : string;
  vault_id : string;
  agent_id : string option;  (** [None] once the agent is deleted. *)
  agent_name : string;
  session_id : string option;
  session_label : string option;
  status : proposal_status;
      (** [Expired] also for a pending one past [expires_at]. *)
  services : Service.t list;
  credentials : slot list;
  message : string option;
  created_at : Ptime.t;
  expires_at : Ptime.t;
  decided_by : string option;  (** The email of the user who decided. *)
  decided_at : Ptime.t option;
  reason : string option;
}

val proposal_lifetime : Ptime.Span.t
(** 24 hours. *)

val max_proposal_services : int
val max_proposal_slots : int

val max_pending_per_vault : int
(** 20. *)

val max_pending_per_agent : int
(** 5, across vaults. *)

val create_proposal :
  t ->
  session:usable ->
  services:Service.t list ->
  credentials:slot list ->
  message:string option ->
  now:Ptime.t ->
  proposal r
(** A pending proposal of the session's agent on its vault, recorded with the
    agent as the actor. [Forbidden] when the vault does not take proposals;
    [Conflict] past {!max_pending_per_vault} or {!max_pending_per_agent};
    [Invalid] when a service uses a credential that is neither in the vault nor
    a slot, when a service uses or a slot replaces an OAuth credential of the
    vault, or when more than one slot is an OAuth one. *)

val list_proposals : t -> vault_id:string -> now:Ptime.t -> proposal list r
(** Newest first. *)

val get_proposal :
  t ->
  ?agent_id:string ->
  vault_id:string ->
  string ->
  now:Ptime.t ->
  proposal r
(** With [agent_id], only that agent's. *)

val expire_proposals : t -> now:Ptime.t -> unit r
(** Marks the pending proposals past their time expired, recorded as the system.
    Removing an agent's access, or the agent, expires its pending proposals on
    the vault in the same transaction. *)

(** {2 Approving, in the Web UI} *)

type proposal_view = {
  proposal : proposal;
  vault : vault;
  vault_services : service list;
  vault_keys : (string * bool) list;
      (** The vault's credential keys, with [true] for an OAuth one. *)
  vault_token_urls : string list;
      (** The token URLs of the vault's OAuth credentials. *)
  vault_authorize_urls : string list;
      (** The authorization URLs of the vault's connected OAuth credentials. *)
  version : string;
      (** A hash of the proposal's status, the vault's policy and the times of
          its services and credentials. *)
}

val view_proposal :
  t -> vault_id:string -> string -> now:Ptime.t -> proposal_view r
(** The proposal and what it would change, read together. *)

type approval =
  | Approved of proposal
  | Stale of proposal_view
      (** Something changed since the page was shown: nothing was written. *)

type oauth_write = {
  oauth_key : string;
  oauth_ciphertext : string;  (** The access token, sealed as a value. *)
  oauth_client : oauth_client;
  oauth_secrets : oauth_secrets;
  oauth_expires_at : Ptime.t option;
  oauth_authorize_url : string;
}
(** An OAuth credential that was just connected, for the proposal's OAuth slot.
*)

val approve_proposal :
  t ->
  ?oauth:oauth_write ->
  vault_id:string ->
  string ->
  version:string ->
  values:(string * string) list ->
  now:Ptime.t ->
  approval r
(** In one transaction, as the request's actor: checks [version] against the
    current state, takes the sealed value of every slot from [values], checks
    each service again as {!create_service} does, then sets the credentials,
    creates or replaces the services by name, and marks the proposal approved.
    Every record carries the proposal's ID. A proposal with an OAuth slot needs
    [oauth], for that key and with the slot's client and authorization URL; it
    is written as {!set_oauth_credential} does. [Invalid] when the proposal is
    not pending, a value is missing, [oauth] is missing or is not the slot's, or
    a check fails; [Conflict] when a rule is taken. *)

val reject_proposal :
  t ->
  vault_id:string ->
  string ->
  reason:string option ->
  now:Ptime.t ->
  unit r
(** [Invalid] when the proposal is not pending. *)

(** {1 Stored rows that this version would not accept} *)

type stored_problem = {
  vault : string;  (** Its name. *)
  what : string;  (** ["service <name>"], ["proposal <id>"], ... *)
  problem : string;
}

val stored_problems : t -> now:Ptime.t -> stored_problem list r
(** For [keystile doctor]: the services, and the services of pending proposals,
    whose path prefix this version would refuse or write otherwise (see
    {!Keystile_core.Path.is_valid_prefix}), and the rows of services and
    proposals that do not decode. Reads only. *)

(** {1 Settings} *)

val get_setting : t -> string -> string option r
val set_setting : t -> string -> string -> unit r

val set_settings : t -> (string * string) list -> unit r
(** In one transaction. *)

(** {1 OpenID Connect logins} *)

val put_oidc_flow :
  t ->
  key_hash:string ->
  ciphertext:string ->
  expires_at:Ptime.t ->
  now:Ptime.t ->
  max_flows:int ->
  unit r
(** Keeps a login that waits for the provider, after removing the expired ones.
    When [max_flows] wait, the oldest are removed. Each statement commits on its
    own, without the write lock of a transaction; when removing fails, it only
    warns, and the login is kept. *)

val take_oidc_flow : t -> key_hash:string -> string option r
(** Removes a login and gives its ciphertext, once: of two servers that take it
    at once, one gets it. *)

(** {1 Copying a database} *)

val row_counts : t -> (string * int) list r
(** The number of rows in each table that {!copy_into} copies. Fails if the
    database's schema is not the latest. *)

val check_copy_target : Uri.t -> unit r
(** Fails unless the PostgreSQL database at the URL is empty, or a keystile
    database of this version. It does not migrate it: call it before
    {!open_url}, which does. *)

val copy_into : from:t -> into:t -> (string * int) list r
(** Copies every table of [from] into [into], whose tables must be empty, and
    returns the number of rows in each. [from] is read in one transaction and
    not changed; [into] is written in one transaction, so that a failure leaves
    it empty. Ciphertexts are copied as they are, so the same master password
    unlocks the copy. Both must have the latest schema. *)

(** {1 Connecting OAuth credentials} *)

val put_oauth_connect_flow :
  t ->
  user_id:string ->
  key_hash:string ->
  ciphertext:string ->
  expires_at:Ptime.t ->
  now:Ptime.t ->
  max_flows_per_user:int ->
  max_flows:int ->
  unit r
(** Keeps a connection that [user_id] started and that waits for the provider,
    after removing the expired ones. When [max_flows_per_user] of that user
    wait, their oldest is removed; when [max_flows] wait in all, the oldest is
    removed. *)

val take_oauth_connect_flow :
  t -> key_hash:string -> now:Ptime.t -> string option r
(** Removes a connection and gives its ciphertext if it has not expired, once:
    of two servers that take it at once, one gets it. *)
