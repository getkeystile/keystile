(** The HTTP client that {!Oidc} uses to reach the provider: HTTP/1.1 over
    ocaml-tls, one connection per request. *)

val ca_authenticator : string -> (X509.Authenticator.t, string) result
(** Trusts the certificates of a PEM file instead of the system's: for a
    provider with a private CA. *)

val http :
  ?timeout:float ->
  ?max_body:int ->
  authenticator:X509.Authenticator.t ->
  unit ->
  Oidc.http
(** A request fails after [timeout] (10) seconds, and a response body over
    [max_body] (1 MiB) fails. HTTP without TLS is for loopback only (see
    {!Oidc.secure_uri}); other URIs fail. *)
