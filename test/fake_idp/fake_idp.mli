(** An OpenID Connect provider on a loopback port, for the tests. *)

type t

val start : ?tls:Tls.Config.server -> unit -> t Lwt.t
(** Listens on 127.0.0.1. With [tls], its issuer is [https://localhost:<port>],
    else [http://127.0.0.1:<port>]. *)

val issuer : t -> string

val authorize :
  ?auth_time:int option ->
  ?email:string option ->
  ?claims:(string * Yojson.Safe.t) list ->
  t ->
  subject:string ->
  Uri.t ->
  (string * string) list
(** What the provider does in the browser: [subject] logs in, and the provider
    gives the query to send back to the redirect URI, with a code that its token
    endpoint takes once, with the PKCE verifier and the same redirect URI. The
    ID token's [auth_time] is [auth_time] (Unix time; [None] leaves it out), by
    default now. Its [email] is [email] ([None] leaves it out), by default
    [<subject>@example.com], and [claims] are added to it. *)

val token_requests : t -> (string * string) list list
(** The forms sent to the token endpoint, the last first. *)
