(** An OAuth token endpoint for the tests, over TLS on a loopback port, at
    [https://localhost:PORT/token]. It accepts only the refresh token that it
    gave last ([invalid_grant] otherwise), so that a credential that loses a
    rotated refresh token fails as it would at a real provider. *)

type answer =
  | Tokens  (** A new access token, [access-N]. *)
  | Error of int * string  (** This status and this [error] code. *)
  | Echo of int
      (** This status, with the request's form, secrets and all, in
          [error_description]: an endpoint that echoes. *)
  | Raw of int * string  (** This status and this body. *)
  | Endless_headers  (** A status line, then headers without end. *)
  | Endless_status  (** A status line without end. *)

type t = {
  url : string;
  mutable answer : answer;  (** [Tokens] at first. *)
  mutable rotate : bool;
      (** Give a new refresh token, [refresh-N], with each access token (at
          first). *)
  mutable delay : float;  (** Seconds to wait before answering (0 at first). *)
  mutable before : unit -> unit Lwt.t;
      (** Runs before each answer (nothing at first). *)
  mutable expires_in : int option;  (** 3600 at first. *)
  mutable refresh_token : string;  (** The one that it accepts. *)
  mutable issued : int;  (** Access tokens given. *)
  mutable code : (string * string) option;
      (** An authorization code that it accepts once, and the PKCE challenge
          (S256) that its [code_verifier] must match. *)
  mutable requests : ((string * string) list * (string * string) list) list;
      (** Headers (lower-case names) and form of each request, latest first. *)
}

val start : tls:Tls.Config.server -> refresh_token:string -> unit -> t Lwt.t
