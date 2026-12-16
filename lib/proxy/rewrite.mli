(** How a request is changed before it goes upstream: step 5.2 of "Proxy flow"
    in [site/src/content/docs/how-it-works/proxy-flow.md]. Values are looked up
    by credential key; the caller decrypts them. *)

open Keystile_core

type headers = (string * string) list
(** In order; names as sent. *)

val strip_hop_by_hop : headers -> headers
(** Removes [Proxy-Authorization], [Proxy-Connection], [Keep-Alive], [TE],
    [Trailer], [Transfer-Encoding] and the headers that [Connection] names.
    [Connection] and [Upgrade] stay when [Connection] has the [upgrade] token,
    so that WebSocket upgrades work. *)

type request = { path : string; query : string option; headers : headers }

type error = Substitution.error =
  | Not_allowed of string
      (** A placeholder in the path, or in a query parameter or a header that
          the service does not allow for substitutions. *)
  | Bad_value of string  (** A value cannot go in a header. *)

val apply :
  Service.t -> (string -> string) -> request -> (request, error) result
(** Sets the headers of the service's auth (replacing headers of the same name,
    case-insensitively), and replaces the placeholders of its substitutions in
    the query parameters and the headers that the service allows. A placeholder
    left anywhere else in the path, the query or the headers fails with
    [Not_allowed]. *)

val body_substitutions : Service.t -> bool
(** Whether the service replaces placeholders in bodies, so that the proxy must
    read the whole body first. *)

val apply_body : Service.t -> (string -> string) -> headers -> string -> string
(** Replaces placeholders in a body, as its [Content-Type] and
    [Content-Encoding] allow. *)

val get : headers -> string -> string option
(** The first header with this name, case-insensitively. *)

val remove : headers -> string -> headers
