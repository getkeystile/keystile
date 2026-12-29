(** The HTTP client for keystile's own requests: to an OpenID Connect provider,
    and to the token endpoint of an OAuth credential. HTTP/1.1 over ocaml-tls,
    one connection per request. It does not read [HTTP_PROXY] and does not
    follow redirects. *)

exception Forbidden_address of string
(** The host resolved only to addresses that [allow_address] refuses. *)

exception Tls_failed of string
(** The TLS handshake failed: the host, and why ({!Client_tls.failure}). *)

val ca_authenticator : string -> (X509.Authenticator.t, string) result
(** Trusts the certificates of a PEM file instead of the system's: for a
    provider with a private CA. *)

val form : (string * string) list -> string
(** [application/x-www-form-urlencoded], keeping only the unreserved characters
    of RFC 3986. *)

val form_encode : string -> string
(** One value of {!form}. *)

type counter = {
  mutable read : int;  (** Bytes read through {!limited}. *)
  mutable limit : int;  (** How many it may read. *)
  mutable whole : bool;
      (** Whether the end of the connection is an error: while a message that
          says where it ends is read. *)
}

val limited : counter -> Lwt_io.input_channel -> Lwt_io.input_channel
(** A channel that reads from another one, and fails once more than
    [counter.limit] bytes were read: cohttp reads a status line and headers of
    any length. Raising [counter.limit] lifts the limit, after the head, say. At
    the end of the other channel it fails with [End_of_file] while
    [counter.whole]: cohttp takes that end for the end of the message, and its
    [read_line] gives [None] for some lines that did arrive too. *)

val max_head : int
(** 16 KiB: room for a response's status line and headers. *)

val request :
  ?timeout:float ->
  ?max_body:int ->
  ?allow_address:(Ipaddr.t -> bool) ->
  authenticator:X509.Authenticator.t ->
  headers:(string * string) list ->
  string ->
  Uri.t ->
  string option ->
  (int * string) Lwt.t
(** [request meth uri body] gives the status and the body of the response. A
    body is sent as a form ({!form}). The host is connected to only at the
    addresses that [allow_address] (all by default) allows, else
    {!Forbidden_address}. HTTPS is checked with [authenticator] and the host's
    name, and keys that are too short are refused ({!Client_tls}), else
    {!Tls_failed}. It fails after [timeout] (10) seconds, and when the response
    body is over [max_body] (1 MiB), or when the whole response is over
    [max_body + max_head]. The URI's scheme is [http] or [https]: the caller
    decides which it allows. *)
