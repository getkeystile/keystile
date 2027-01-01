(** Logging in to the Web UI with OpenID Connect: the authorization code flow
    with PKCE against one provider found by discovery, and the checks of its ID
    tokens. See "Ways to authenticate" in
    [site/src/content/docs/how-it-works/authentication.md] and
    [docs/adr/013-log-in-with-openid-connect.md].

    Only RS256 and ES256 signatures are accepted. HTTP goes through {!http}, so
    that tests can answer for the provider. *)

(** {1 The provider} *)

val secure_uri : Uri.t -> bool
(** HTTPS, or HTTP to [localhost], [127.0.0.1] or [::1]. *)

val discovery_uri : string -> Uri.t
(** [<issuer>/.well-known/openid-configuration]. *)

type provider = {
  issuer : string;
  authorization_endpoint : Uri.t;
  token_endpoint : Uri.t;
  jwks_uri : Uri.t;
  token_auth : [ `Basic | `Post ];
      (** How a client with a secret authenticates at the token endpoint:
          [client_secret_basic] unless the provider supports only
          [client_secret_post]. *)
}

val provider_of_json : issuer:string -> string -> (provider, string) result
(** Reads a discovery document. Fails if its issuer is not exactly [issuer], or
    an endpoint is missing or not {!secure_uri}. *)

(** {1 Keys} *)

type jwk

val jwks_of_json : string -> (jwk list, string) result
(** The signing keys of a JWK set: RSA keys of 2048 bits or more, and EC keys on
    P-256. Other keys, and keys whose [use] is not [sig], are left out. *)

(** {1 ID tokens} *)

type token_error =
  [ `Malformed of string
  | `Alg of string  (** An algorithm other than RS256 and ES256. *)
  | `Key_mismatch  (** The key named by [kid] is not for the algorithm. *)
  | `Unknown_key
  | `Signature
  | `Issuer
  | `Audience
  | `Azp
  | `Expired
  | `Issued_in_future
  | `Too_old  (** Issued more than 10 minutes ago. *)
  | `Nonce ]

type claims = {
  sub : string;
  email : string option;
  auth_time : float option;
      (** When the user last authenticated at the provider, Unix time. *)
  payload : (string * Yojson.Safe.t) list;  (** All the claims, as given. *)
}

val leeway : int
(** 60 seconds, for clocks that differ. *)

val verify_id_token :
  keys:jwk list ->
  issuer:string ->
  client_id:string ->
  nonce:string ->
  now:Ptime.t ->
  string ->
  (claims, token_error) result
(** Checks the signature, then that [iss] is [issuer], [aud] has [client_id],
    [azp] (required with more than one audience) is [client_id], [exp] has not
    passed, [iat] is neither in the future nor older than 10 minutes, and
    [nonce] is [nonce]; each with {!leeway}. *)

val pkce_challenge : string -> string
(** The S256 challenge of a verifier: base64url of its SHA-256. *)

(** {1 The login flow} *)

type http = {
  get : Uri.t -> (int * string) Lwt.t;
  post_form :
    Uri.t ->
    headers:(string * string) list ->
    (string * string) list ->
    (int * string) Lwt.t;
}
(** The status and the body of a response. Failures are exceptions. *)

type config = {
  issuer : string;
  client_id : string;
  client_secret : string option;  (** [None]: a public client, PKCE only. *)
  redirect_uri : string;
}

val flow_lifetime : int
(** 10 minutes. *)

type 'a flow = {
  state : string;
  nonce : string;
  verifier : string;  (** PKCE's. *)
  expires : float;  (** Unix time. *)
  data : 'a;
}
(** A login that waits for the provider. It carries a value of type ['a] from
    its start to its end, such as whom to link the identity to. *)

type 'a flows = {
  put : string -> 'a flow -> (unit, string) result Lwt.t;
  take : string -> ('a flow option, string) result Lwt.t;
      (** Removes the flow of the key, and gives it if there was one. *)
}
(** Where flows wait, by the key in the browser's cookie: in the memory of the
    process, or in the database, for several servers. *)

val memory_flows : ?max_flows:int -> unit -> 'a flows
(** At most [max_flows] (20,000) flows wait for the provider at once. When there
    are that many, starting one drops the oldest. *)

type 'a t
(** A client for one provider. *)

val create : ?flows:'a flows -> ?max_flows:int -> config -> http -> 'a t
(** Flows wait in [flows], or in {!memory_flows} with [max_flows]. *)

val with_flows : 'a t -> 'a flows -> 'a t
(** The same client, before it is used, with its flows in [flows]. *)

val config : 'a t -> config

type identity = {
  issuer : string;
  subject : string;
  email : string option;
  auth_time : float option;  (** The ID token's [auth_time], if it has one. *)
  claims : (string * Yojson.Safe.t) list;  (** All the ID token's claims. *)
}

(** {2 Creating users at their first login}

    See [docs/adr/045-create-users-at-their-first-openid-connect-login.md]. *)

type required_claim = { claim : string; value : string }
(** A claim that an ID token must carry for keystile to create its user. *)

val required_claim_of_string : string -> (required_claim, string) result
(** [NAME=VALUE], split at the first [=], each non-empty and at most 255 bytes:
    [NAME] printable ASCII without spaces, [VALUE] UTF-8 without control
    characters (C0, DEL, C1), spaces allowed, such as [groups=開発チーム]. *)

val string_of_required_claim : required_claim -> string

val has_claim : required_claim -> identity -> bool
(** The top-level claim [claim] is the string [value], or an array with the
    string [value] in it; compared byte for byte, with case. A claim that is
    missing, of another type ([null], a number, an object), or an empty string
    or array does not match. *)

val email_verified : identity -> bool option
(** The ID token's [email_verified]: a boolean, or the strings [true] and
    [false] that some providers send. *)

val usable_email : string -> bool
(** An ASCII address of at most 254 bytes, [local@domain]: the local part with
    the characters of RFC 5322's dot-atom only, the domain with letters, digits,
    dots and hyphens, in two labels or more. Without spaces, control characters,
    quotes or angle brackets, so it is safe to log and show. *)

type error =
  [ `No_flow  (** No flow for the cookie: missing, used, or expired. *)
  | `State
  | `Provider of string
    (** The provider answered with an error, such as [access_denied], or the
        token endpoint refused the code with a 4xx. *)
  | `Unavailable of string
    (** The discovery document, the keys or the token endpoint failed. *)
  | `Token of token_error ]

val error_message : error -> string
(** Never contains a code, a token or a secret. It is one line: control
    characters from the browser, the provider or the database are escaped. *)

val jwks_refresh_interval : int
(** 5 minutes: the keys are fetched again for an unknown key at most this often.
*)

val discover :
  'a t -> now:Ptime.t -> (unit, [> `Unavailable of string ]) result Lwt.t
(** Fetches the discovery document, if it has not been fetched: to report a
    wrong issuer when keystile starts. {!start} fetches it otherwise. *)

val form_encode : string -> string
(** [application/x-www-form-urlencoded], keeping only the unreserved characters
    of RFC 3986. *)

val start :
  ?fresh:bool ->
  'a t ->
  now:Ptime.t ->
  'a ->
  (string * Uri.t, [> `Unavailable of string ]) result Lwt.t
(** Begins a flow: a new state, nonce and PKCE verifier, kept for
    {!flow_lifetime}. Gives the flow's key, for a cookie, and where to send the
    browser. Fetches the discovery document if it has not been fetched. With
    [~fresh:true], asks the provider to authenticate the user again, with
    [prompt=login] and [max_age=0]: the ID token then carries [auth_time]. *)

val finish :
  'a t ->
  now:Ptime.t ->
  flow:string option ->
  (string * string) list ->
  (identity * 'a, error) result Lwt.t
(** Ends the flow of the key [flow] with the query of the redirect: the flow is
    used up whatever happens. Checks the state, exchanges the code with the
    verifier, and checks the ID token. Access and refresh tokens are dropped. *)
