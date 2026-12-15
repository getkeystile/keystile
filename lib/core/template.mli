(** Header templates such as ["Token {{ API_KEY }}"]. *)

type t

val parse : string -> (t, string) result
(** Parses text with [{{ KEY }}] references; spaces inside the braces are
    optional. Keys must be valid credential keys. *)

val keys : t -> string list
(** The credential keys referenced, without duplicates, in order. *)

val render : t -> (string -> string) -> string
(** [render t value] replaces each reference by [value key]. *)

val to_string : t -> string
