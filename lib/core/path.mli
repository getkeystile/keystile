(** Request paths and path prefixes. *)

val normalize : string -> string
(** Decodes percent-encoded unreserved characters (RFC 3986: letters, digits,
    [-], [.], [_], [~]) and puts the hex digits of the other percent-encodings
    in upper case, so that equivalent paths compare equal. The query must
    already be removed. *)

val check : string -> (unit, string) result
(** Refuses a normalized path that does not start with [/], or that has an empty
    segment ([//]) or a [.] or [..] segment, also when percent-encoded. Servers
    resolve such paths to other paths, so a prefix could not tell what a request
    reaches. A trailing [/] is allowed. *)

val validate_prefix : string -> (string, string) result
(** A path prefix starts with [/], has no query or fragment and passes {!check}.
    Returns it normalized. *)

val has_prefix : prefix:string -> string -> bool
(** [has_prefix ~prefix path] on normalized values, byte by byte. *)
