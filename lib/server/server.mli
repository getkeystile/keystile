(** Starting keystile: the data directory, [keystile init], unlocking with the
    master password, and [keystile server]. The command line is in [bin/]. *)

module Crypto = Keystile_crypto.Crypto
module Store = Keystile_store.Store

val default_data_dir : ?getenv:(string -> string option) -> unit -> string
(** [$KEYSTILE_DATA_DIR], else [$XDG_DATA_HOME/keystile], else
    [~/.local/share/keystile]. *)

val db_path : string -> string
(** The database file in a data directory. *)

val min_password_length : int
(** 12, for the master password and the passwords of owners. *)

(** Where the database is: [keystile.db] in a data directory, or a PostgreSQL
    URL. *)
type database = Data_dir of string | Url of Uri.t

val describe : database -> string
(** The data directory, or the URL without its password. *)

val init :
  ?scrypt:Crypto.scrypt_params ->
  database:database ->
  master_password:string ->
  email:string ->
  owner_password:string ->
  unit ->
  (unit, string) result Lwt.t
(** Creates the data directory (mode 0700) and the database, or the tables in a
    PostgreSQL database, a data key wrapped with the master password, the CA,
    and the first owner. Refuses if the database already has a data key.
    [scrypt] is for tests. *)

val with_store :
  database ->
  (Store.t -> ('a, string) result Lwt.t) ->
  ('a, string) result Lwt.t
(** Opens the database, and closes it afterwards. Fails if there is no database
    in the data directory. *)

val with_store_read_only :
  database ->
  (Store.t -> ('a, string) result Lwt.t) ->
  ('a, string) result Lwt.t
(** Like {!with_store}, but reads only, and applies no migrations: for
    [keystile doctor]. *)

val migrate_db :
  data_dir:string ->
  url:Uri.t ->
  dry_run:bool ->
  ((string * int) list, string) result Lwt.t
(** [keystile migrate-db]: copies the SQLite database of [data_dir] into the
    PostgreSQL database at [url], which must be empty, and returns the rows of
    each table. With [dry_run], only counts the rows of [data_dir]. *)

val unlock :
  Store.t -> master_password:string -> (Crypto.key, string) result Lwt.t
(** The data key. Fails with a wrong password. *)

val ca_pem : Store.t -> (string, string) result Lwt.t
(** The CA certificate, in PEM. *)

(** {1 Retention of the request log and of the record of changes} *)

type retention = { days : int; max_rows_per_vault : int; audit_days : int }

val default_retention : retention
(** 7 days and 10,000 rows per vault. *)

val retention : Store.t -> retention Lwt.t
(** From the settings [log_retention_days], [log_max_rows_per_vault] and
    [audit_retention_days]. *)

val trim_logs : Store.t -> now:Ptime.t -> (unit, string) result Lwt.t
(** Trims the request log and the record of changes, and marks the proposals
    past their time expired. *)

(** {1 The server} *)

type oidc = {
  public_url : string;
      (** Where browsers reach keystile; the provider sends them back to
          [<public_url>/oidc/callback]. *)
  issuer : string;
  client_id : string;
  client_secret : string option;  (** [None]: a public client. *)
  name : string;  (** The provider's name on the login page. *)
  ca_file : string option;
      (** Certificates to trust for the provider instead of the system's. *)
  create_users : bool;
      (** Create users at their first login; needs [create_users_claim]. *)
  create_users_claim : string option;
      (** [NAME=VALUE]: the claim that an ID token needs for that. *)
}

type web_socket = {
  path : string;
  group : string option;  (** The socket's group; [None]: keystile's. *)
}
(** A Unix socket for a reverse proxy on the same machine. *)

type config = {
  database : database;
  api : Unix.sockaddr option;
      (** The Web API and the Web UI; [None] turns them off. *)
  web_socket : web_socket option;
      (** The Web API and UI on a Unix socket too, whose [X-Forwarded-For] is
          believed. See {!Web_listener.listen_unix}. *)
  proxy : Unix.sockaddr option;  (** [None] turns the proxy off. *)
  proxy_public : (string * int) option;
      (** Where agents reach the proxy, for the proxy URLs that keystile hands
          out. [None]: the address it listens on, with loopback for 0.0.0.0 and
          [::]. *)
  allow_private : Ipaddr.Prefix.t list;
      (** See {!Keystile_proxy.Proxy.config}. *)
  upstream_authenticator : X509.Authenticator.t option;
      (** [None]: the system trust store. *)
  resolve : (string -> Ipaddr.t list Lwt.t) option;
      (** [None]: the system resolver. *)
  secure_cookies : bool;  (** See {!Keystile_web.Api.t}. *)
  trusted_proxies : Ipaddr.Prefix.t list;
      (** Reverse proxies in front of the Web API, whose [X-Forwarded-For] is
          believed. See {!Keystile_web.Trusted_proxy}. *)
  proxy_limits : Keystile_proxy.Proxy.limits;
      (** Connections and timeouts of the proxy. *)
  web_limits : Web_listener.limits;
      (** Connections and timeouts of the Web API and UI. *)
  oidc : oidc option;  (** Logging in with an OpenID Connect provider. *)
  password_login : bool;
      (** [false] needs [oidc]. See {!Keystile_web.Api.t}. *)
  max_sessions_per_agent : int;  (** See {!Keystile_web.Api.t}. *)
  public_url : string option;
      (** Where browsers reach the Web UI. Connecting an OAuth credential needs
          it: the provider sends the browser back to
          [<public_url>/oauth/callback]. *)
}

val parse_proxy_address : string -> (string * int, string) result
(** [HOST:PORT] for [proxy_public]: a DNS name or an IP address (not 0.0.0.0 or
    [::]; IPv6 in brackets) and a port from 1 to 65535. The host comes back
    without brackets. *)

val connect_callback : config -> (Uri.t option, string) result
(** [<public_url>/oauth/callback], where providers send the browser back when an
    OAuth credential is connected. *)

val oidc_client :
  ?http:Keystile_oidc.Oidc.http ->
  config ->
  (Keystile_web.Api.oidc option, string) result
(** Checks the OpenID Connect settings, and makes the client. [http] is for
    tests. *)

type listening = Proxy of Unix.sockaddr | Api of Unix.sockaddr

val serve :
  config ->
  master_password:string ->
  on_ready:(listening -> unit) ->
  (unit, string) result Lwt.t
(** Unlocks the data key, loads the CA, starts the listeners and trims the
    request log every 15 minutes. Returns only on an error at start. *)
