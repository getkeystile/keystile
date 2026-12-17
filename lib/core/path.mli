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
    segment, also when percent-encoded or followed by path parameters ([..;],
    [.;x]). Servers resolve such paths to other paths, so a prefix could not
    tell what a request reaches. A trailing [/] is allowed. *)

val validate_prefix : string -> (string, string) result
(** A path prefix starts with [/], has no query or fragment and passes {!check}.
    Returns it normalized. *)

val is_valid_prefix : string -> bool
(** [validate_prefix p = Ok p]: [p] is a prefix that keystile would store as it
    is. A stored prefix that is not was written by a version that accepted it;
    [keystile doctor] reports it. *)

val has_prefix : prefix:string -> string -> bool
(** [has_prefix ~prefix path] on normalized values, byte by byte. *)
