(** Roles. A user has one role on the instance, and may have a role on each
    vault (see "Users and roles" in
    site/src/content/docs/how-it-works/authentication.md). Agents have no role:
    they are not users. *)

type instance =
  | Owner  (** Users, roles, settings, the master password, every vault. *)
  | Member  (** Creates agents; sees the vaults it is a member of. *)
  | No_access  (** Only its own account, and the vaults it is a member of. *)

val instance_of_string : string -> (instance, string) result
val string_of_instance : instance -> string

val instance_at_least : instance -> instance -> bool
(** [instance_at_least need role]: whether [role] can do what [need] can. *)

val instances : instance list
(** From the most to the least. *)

type vault =
  | Admin
      (** Members and their roles, the vault's name and policy, deletion. *)
  | Member
      (** Credentials, services, which agents have access, everyone's sessions
          and run tokens. *)
  | Proxy
      (** Sees the vault's setup and log; creates sessions and run tokens for
          the agents that have access, and revokes its own. *)

val vault_of_string : string -> (vault, string) result
val string_of_vault : vault -> string

val vault_at_least : vault -> vault -> bool
(** [vault_at_least need role]: whether [role] can do what [need] can. *)

val vaults : vault list
(** From the most to the least. *)
