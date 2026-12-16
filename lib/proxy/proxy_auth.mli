(** The [Proxy-Authorization] header that agents send: the session token, and
    optionally the vault name. See "Proxy flow" in
    [site/src/content/docs/how-it-works/proxy-flow.md]. *)

type t = { token : string; vault : string option }

val parse : string -> t option
(** [Basic base64(token:vault)], [Basic base64(token)] or [Bearer token]. The
    scheme is case-insensitive. An empty token is refused. *)
