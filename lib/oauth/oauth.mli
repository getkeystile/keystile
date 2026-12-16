(** The token endpoint of an OAuth credential: refreshing an access token with a
    refresh token (RFC 6749, section 6). See "OAuth credentials" in
    [site/src/content/docs/how-it-works/oauth-credentials.md].

    Nothing that the endpoint answers is kept but the HTTP status, a known error
    code, and the tokens: an endpoint may echo a token in its error description,
    so that text never reaches an error, a log or the database. *)

type token_auth = [ `None | `Basic | `Post ]
(** How keystile shows the client to the token endpoint: [`None] sends only
    [client_id] (a public client), [`Basic] sends the client secret in
    [Authorization: Basic], [`Post] sends it in the form. *)

val token_auth_of_string : string -> (token_auth, string) result
val string_of_token_auth : token_auth -> string

type client = {
  token_url : Uri.t;
  client_id : string;
  token_auth : token_auth;
  client_secret : string option;
  scopes : string option;  (** Space-separated, as in [scope]. *)
}

val check_token_url : string -> (Uri.t, string) result
(** An absolute [https] URL with a host, and without user information or a
    fragment. *)

val check_authorize_url : string -> (Uri.t, string) result
(** As {!check_token_url}: the provider's authorization endpoint, where the
    browser is sent. Parameters in it, such as [access_type=offline], are kept.
*)

val check_client :
  token_auth:token_auth -> client_secret:string option -> (unit, string) result
(** [`Basic] and [`Post] need a client secret, and [`None] takes none. *)

type tokens = {
  access_token : string;
  refresh_token : string option;
      (** A new refresh token, when the endpoint rotates them. *)
  expires_in : int option;  (** Seconds. *)
}

(** The text of a failure is a short code from a fixed set, such as
    [HTTP 400 invalid_grant] or [timeout]: it never holds what the endpoint
    sent. *)
type failure =
  | Rejected of string
      (** The endpoint refused the refresh token or the client (a 4xx other than
          408 and 429, or an answer that is not a token response). Trying again
          with the same tokens would fail again. *)
  | Unavailable of string
      (** A 5xx, 408 or 429, a timeout, or a failed connection: it may work
          later. *)

val failure_code : failure -> string

type http =
  Uri.t -> headers:(string * string) list -> string -> (int * string) Lwt.t
(** POSTs a form, and gives the status and the body of the response. It may fail
    with an exception: {!refresh} turns it into [Unavailable], or [Rejected] for
    {!Keystile_http_client.Http_client.Forbidden_address}. *)

val timeout : float
(** 10: seconds that {!http} gives a request by default. *)

val http :
  ?timeout:float ->
  authenticator:X509.Authenticator.t ->
  allow_address:(Ipaddr.t -> bool) ->
  unit ->
  http
(** Through {!Keystile_http_client.Http_client.request}: 10 seconds, a response
    of at most 64 KiB, HTTPS only. *)

val refresh :
  http -> client -> refresh_token:string -> (tokens, failure) result Lwt.t
(** A [token_type] other than [Bearer] (in any case) is
    [Rejected "invalid_response"]; a response without one is taken as bearer. *)

(** {1 Connecting}

    The authorization code grant with PKCE (S256), for a credential made by
    sending the owner's browser to the provider. *)

val authorization_url :
  authorize_url:Uri.t ->
  client ->
  redirect_uri:Uri.t ->
  state:string ->
  verifier:string ->
  Uri.t
(** [authorize_url] with [response_type=code], the client ID, [redirect_uri],
    the scopes, [state] and the challenge of [verifier]. These replace any of
    the same name in [authorize_url]; its other parameters stay. *)

val exchange_code :
  http ->
  client ->
  code:string ->
  redirect_uri:Uri.t ->
  verifier:string ->
  (tokens, failure) result Lwt.t
(** [grant_type=authorization_code], showing the client as {!refresh} does.
    Failures are as for {!refresh}. *)
