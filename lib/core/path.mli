(** Request paths and path prefixes. *)

val well_formed : string -> bool
(** Every [%] is followed by two hex digits (RFC 3986, section 2.1). *)

val normalize : string -> string
(** Decodes percent-encoded unreserved characters (RFC 3986: letters, digits,
    [-], [.], [_], [~]) and puts the hex digits of the other percent-encodings
    in upper case, so that equivalent paths compare equal. The query must
    already be removed. A path that is not {!well_formed} is returned as it is,
    for {!check} to refuse, so that [normalize (normalize p) = normalize p] for
    every [p]. *)

val check : string -> (unit, string) result
(** Refuses a normalized path that does not start with [/], that is not
    {!well_formed}, or that has an empty segment ([//]) or a [.] or [..]
    segment, also when percent-encoded, followed by path parameters ([..;],
    [.;x]) or next to an encoded slash ([..%2Fx], [a%5C..]). Servers resolve
    such paths to other paths, so a prefix could not tell what a request
    reaches. A trailing [/] is allowed, and so are encoded slashes that follow
    each other ([https%3A%2F%2Fexample.com]). *)

val decoded : string -> string
(** A normalized path with every percent-encoded byte decoded except [%25],
    [%2F] and [%5C]: how a server reads the names in it. Only to compare paths:
    an encoded reserved character is not the same as the character itself (RFC
    3986, section 2.2), so keystile neither matches nor forwards this. *)

val with_slashes : string -> string
(** A normalized path with [/] for each [%2F] and [%5C], and one [/] where
    several follow each other: how a server reads it that decodes the path
    before it splits it into segments. Other servers keep an encoded slash in a
    segment, as part of a name; keystile cannot tell which the upstream does. *)

val validate_prefix : string -> (string, string) result
(** A path prefix starts with [/], has no query or fragment and passes {!check}.
    Returns it normalized. *)

val is_valid_prefix : string -> bool
(** [validate_prefix p = Ok p]: [p] is a prefix that keystile would store as it
    is. A stored prefix that is not was written by a version that accepted it;
    [keystile doctor] reports it. *)

val has_prefix : prefix:string -> string -> bool
(** [has_prefix ~prefix path] on normalized values, byte by byte. *)
