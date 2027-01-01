(** The bytes that the proxy accepts in the parts of a request that it writes
    upstream as they came. cohttp reads a method and a target up to the next
    space and a header value up to the next CR, so a tab or a bare LF in them
    reaches the upstream, which may read a bare LF as the end of a line. *)

val is_tchar : char -> bool
(** A [tchar] of RFC 9110, section 5.6.2. *)

val check_method : string -> (unit, string) result
(** A method is a token: one or more [tchar]. *)

val check_target : string -> (unit, string) result
(** A target (path and query) has no control character, space or DEL
    ([0x00]-[0x20], [0x7F]), and its path has no backslash and no [#]: some
    servers read [\\] as [/], and end the path at [#], which starts a fragment
    and is never sent (RFC 9112, section 3.2). A client writes them as [%5C] and
    [%23], which stay as they are. *)

val check_header : string * string -> (unit, string) result
(** A header name is a token. A value has no control character except the
    horizontal tab: no CR, LF, NUL or DEL (RFC 9110, section 5.5). *)

val check :
  meth:string ->
  target:string ->
  headers:(string * string) list ->
  (unit, string) result
(** All of the above. The message names what is wrong, and never holds the bytes
    that the agent sent, except a header name that is a token. *)

val escape : string -> string
(** Writes control characters, space and DEL as [%XX], for a log that must not
    hold them. Other bytes stay. *)

val printable : string -> string
(** Text from outside, such as a name that a user gave or a provider's answer,
    on one line of the server's log: control characters (C1 and line separators
    too) and bytes that are not UTF-8 become [%XX]. Other text stays as it is,
    spaces too, and escaping twice changes nothing. *)
