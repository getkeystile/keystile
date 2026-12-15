(** Placeholders in requests that are replaced with credential values. *)

type surface = Query | Header | Body

type t = private {
  key : string;  (** The credential key. *)
  placeholder : string;  (** Matched literally, case-sensitively. *)
  surfaces : surface list;  (** Where to replace it. *)
}

val make :
  key:string ->
  placeholder:string ->
  ?surfaces:surface list ->
  unit ->
  (t, string) result
(** [surfaces] defaults to [[Header]]. A placeholder is at least 4 characters of
    RFC 3986 unreserved characters, contains [__] or a character outside
    [[A-Za-z0-9_]], and has at least one letter or digit. *)

val surface_of_string : string -> (surface, string) result
(** ["path"] is refused: a server can show its path back to the agent. *)

val string_of_surface : surface -> string

val replace_all : pattern:string -> by:string -> string -> string
(** Replaces every occurrence of [pattern], left to right. *)

val percent_encode : string -> string
(** Encodes every byte that is not unreserved as [%XX]. Used for values that go
    in a path or a query. *)

val form_encode : string -> string
(** [application/x-www-form-urlencoded]: as {!percent_encode}, with spaces as
    [+]. *)

val json_escape : string -> string
(** Escapes a value for the inside of a JSON string. *)

type body_kind = Form | Json | Raw | Skip

val body_kind :
  content_type:string option -> content_encoding:string option -> body_kind
(** How to replace placeholders in a body: compressed and multipart bodies are
    skipped. *)

(** The functions below replace the placeholders of the substitutions for their
    surface in one pass, left to right: at each position the longest placeholder
    wins, and a value that was put in is not searched again.

    A placeholder of any of the substitutions that would be left in the path,
    the query or a header is refused with [Not_allowed], so that the request is
    not sent: a placeholder is replaced only where the owner allowed it, never
    where the agent chose to put it. *)

type error =
  | Not_allowed of string  (** A placeholder where none is replaced. *)
  | Bad_value of string  (** A value that cannot go where it would be put. *)

val check_path : t list -> string -> (unit, error) result
(** Fails if the path has a placeholder: none is replaced in the path. *)

val apply_query :
  t list ->
  names:string list ->
  (string -> string) ->
  string ->
  (string, error) result
(** Replaces, percent-encoded, in the values of the parameters named in [names]
    (as sent, case-sensitively). Parameters end at [&]; a parameter with a
    placeholder and a [;] is refused. *)

val apply_header :
  t list ->
  names:string list ->
  (string -> string) ->
  name:string ->
  string ->
  (string, error) result
(** Replaces in the value of the header [name] when it is in [names]
    (case-insensitively). Fails with [Bad_value] if a value would put CR, LF or
    NUL in the header. *)

val apply_body : t list -> (string -> string) -> body_kind -> string -> string
