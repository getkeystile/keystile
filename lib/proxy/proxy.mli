(** The proxy: [CONNECT] with TLS interception, and plain HTTP requests in
    absolute form. See "Proxy flow" in
    [site/src/content/docs/how-it-works/proxy-flow.md]. *)

type limits = {
  max_connections : int;
      (** Agent connections served at once. Further ones wait in the listen
          queue until one closes. *)
  max_connections_per_agent : int;
      (** Connections that one agent may have open at once, across all of its
          sessions. One more is refused with 429 ([too_many_connections]) and
          closed. A connection counts for the agent of its first request. *)
  auth_timeout : float;
      (** Seconds to wait for the first request's headers on a new connection,
          before the agent has shown a token. The connection is closed when they
          run out. *)
  header_timeout : float;
      (** Seconds to wait for the next request's headers on a connection whose
          first request was authenticated (between requests on a kept-alive
          connection), and for the TLS handshake in a tunnel. *)
  response_timeout : float;
      (** Seconds to wait for the upstream's response headers (504 beyond).
          Bodies, event streams and WebSockets are not limited. *)
}

val default_limits : limits
(** 100 connections, 64 per agent, 10 s for the first request's headers, 60 s
    for later ones, 600 s for response headers. *)

type config = {
  store : Keystile_store.Store.t;
  dek : Keystile_crypto.Crypto.key;  (** Opens credential values. *)
  ca : Keystile_ca.Ca.t;  (** Signs the certificates of intercepted hosts. *)
  upstream_authenticator : X509.Authenticator.t;
      (** Verifies upstream certificates; see {!system_authenticator}. *)
  allow_private : Ipaddr.Prefix.t list;
      (** Upstream addresses to allow although {!Address.forbidden} refuses
          them; see {!Address.allowed}. *)
  resolve : string -> Ipaddr.t list Lwt.t;  (** Host name to addresses. *)
  oauth : Keystile_oauth.Oauth.http;
      (** Reaches the token endpoints of OAuth credentials; see {!oauth_http}.
      *)
  max_body : int;
      (** The largest request body that is read whole, for body substitutions
          (413 beyond). *)
  now : unit -> Ptime.t;
  limits : limits;
  api_url : string option;
      (** Where agents reach the Web API, without a trailing [/]: a refusal for
          a host that no service allows names
          [<api_url>/api/v1/session/proposals] when the vault takes proposals.
      *)
}

val default_max_body : int
(** 1 MiB, as in "Services" in [site/src/content/docs/how-it-works/services.md].
*)

val system_resolve : string -> Ipaddr.t list Lwt.t
(** [getaddrinfo]. *)

val system_authenticator : unit -> (X509.Authenticator.t, string) result
(** The system trust store (see [ca-certs]). *)

val oauth_http :
  authenticator:X509.Authenticator.t ->
  allow_private:Ipaddr.Prefix.t list ->
  Keystile_oauth.Oauth.http
(** The token endpoints, checked as upstreams are: [authenticator] and the host
    name for TLS, and {!Address.allowed} for the addresses. *)

val handle : config -> Lwt_unix.file_descr -> unit Lwt.t
(** Serves one agent connection, and closes it. Never fails. *)

val listen : Lwt_unix.sockaddr -> Lwt_unix.file_descr Lwt.t
(** A listening socket. *)

val accept_loop : config -> Lwt_unix.file_descr -> unit Lwt.t
(** Accepts connections and serves each with {!handle}, forever, at most
    [limits.max_connections] at once. *)
