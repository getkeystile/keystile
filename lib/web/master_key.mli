(** The data key, wrapped with the master password. See "Encryption and keys" in
    [site/src/content/docs/how-it-works/encryption.md]. *)

module Crypto = Keystile_crypto.Crypto
module Store = Keystile_store.Store

val min_password_length : int
(** 12, for the master password and the passwords of owners. *)

val check_password : string -> string -> (unit, string) result
(** [check_password what password]. *)

val store : Store.t -> Crypto.wrapped_dek -> (unit, string) result Lwt.t

val create : Store.t -> Crypto.wrapped_dek -> (bool, string) result Lwt.t
(** Stores the key if there is none. [false] when there is one already. *)

val unlock :
  Store.t -> master_password:string -> (Crypto.key, string) result Lwt.t
(** The data key. Fails with a wrong password. *)

val change :
  ?scrypt:Crypto.scrypt_params ->
  Store.t ->
  current:string ->
  next:string ->
  (unit, string) result Lwt.t
(** Wraps the data key again with a new password (and [scrypt], by default the
    current parameters). Credentials are not re-encrypted. *)
