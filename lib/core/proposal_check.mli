(** What a person must confirm before approving a proposed service: the checks
    (a) to (e) of "Proposals" in
    [site/src/content/docs/how-it-works/proposals.md]. *)

type warning =
  | New_host of { key : string; used_by : (string * string) list }
      (** (a) An existing credential goes to a destination (host, port and path)
          that no service sends it to now. [used_by] lists the services that use
          it, with their destinations. *)
  | Covers of string list
      (** (b) The service is more specific than these, and takes over some of
          their requests. *)
  | Moves of { host : string * string; port : int option * int option }
      (** (c) The service of the same name changes its host or port, from the
          first to the second. *)
  | Opens_without_auth
      (** (d) A service without credentials in a vault that denies other hosts.
      *)
  | Sends_differently of string list
      (** (e) The service of the same name sends these existing credentials
          differently: another kind of auth, header, prefix or template. *)

val warnings :
  policy:Decision.policy ->
  existing:Service.t list ->
  keys:string list ->
  Service.t ->
  warning list
(** The warnings for one proposed service, given the vault's services and its
    credential keys. *)

val split_registrable : string -> string * string
(** [split_registrable "api.example.co.uk"] is [("api.", "example.co.uk")]: the
    labels before the registrable domain, and the domain, to show it apart. It
    knows a few second-level labels of countries' domains, not the whole Public
    Suffix List. An IP address is all registrable. *)
