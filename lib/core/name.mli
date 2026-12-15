(** Names of vaults, services and agents, credential keys, and session labels.
*)

val validate_slug : string -> (string, string) result
(** A slug: 3 to 64 characters of [a-z], [0-9] and [-], not starting or ending
    with [-]. Returns the name, or why it is not valid. *)

val validate_credential_key : string -> (string, string) result
(** A credential key in [UPPER_SNAKE_CASE]: 1 to 128 characters of [A-Z], [0-9]
    and [_], starting with a letter. *)

val validate_label : string -> (string, string) result
(** A session label, such as a job's ID: 1 to 64 characters of [A-Z], [a-z],
    [0-9] and [-_.:/@=]. *)
