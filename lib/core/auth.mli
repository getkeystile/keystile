(** How a service authenticates requests. *)

type t =
  | Bearer of { token : string }  (** [Authorization: Bearer <token>] *)
  | Basic of { username : string; password : string option }
      (** [Authorization: Basic base64(username:password)] *)
  | Api_key of { key : string; header : string; prefix : string }
      (** [<header>: <prefix><key>] *)
  | Headers of (string * Template.t) list
      (** Headers whose values are templates. *)
  | No_auth  (** No header; the service only allows the host. *)

val validate : t -> (t, string) result
(** Checks the credential keys and the header names. *)

val keys : t -> string list
(** The credential keys that the auth uses. *)

val headers : t -> (string -> string) -> (string * string, string) result list
(** [headers auth value] are the headers to set, given the value of each
    credential key. A value that contains CR, LF or NUL gives an [Error], since
    it would end the header. *)

val base64 : string -> string
(** Standard base64 with padding, for [Basic]. *)
