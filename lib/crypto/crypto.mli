(** Keys, encryption, tokens and password hashes. See "Encryption and keys" in
    [site/src/content/docs/how-it-works/encryption.md].

    Secrets are OCaml strings. The garbage collector may copy them, so keystile
    cannot promise to wipe them from memory. *)

val init_rng : unit -> unit
(** Seeds the random number generator from the operating system. Call once at
    start, before anything else in this module. *)

val random : int -> string
(** [random n] is [n] random bytes. *)

(** {1 Base64url and hex} *)

val base64url : string -> string
(** Base64url without padding (RFC 4648, section 5). *)

val hex : string -> string

val equal : string -> string -> bool
(** Compares in a time that depends only on the lengths. *)

(** {1 scrypt} *)

type scrypt_params = { log_n : int; r : int; p : int }

val default_scrypt : scrypt_params
(** N = 2{^ 17}, r = 8, p = 1: about 128 MiB and a fraction of a second. *)

exception Scrypt_failed
(** scrypt could not be computed: says nothing of the password. *)

val scrypt : scrypt_params -> password:string -> salt:string -> string
(** A 32-byte key, from OpenSSL. Other threads run meanwhile. Raises
    {!Scrypt_failed}, as do the functions below that take a password. *)

val format_scrypt : scrypt_params -> string
(** [ln=17,r=8,p=1]: how the parameters are stored. *)

val parse_scrypt : string -> scrypt_params option
(** The inverse of {!format_scrypt}, within sane bounds and those of RFC 7914.
*)

(** {1 Sealing} *)

type key
(** A 256-bit AES-GCM key. *)

val key_of_string : string -> (key, string) result
(** From 32 bytes. *)

val generate_key : unit -> key * string
(** A new random key, and its 32 bytes, to be wrapped and stored. *)

val seal : key -> context:string -> string -> string
(** AES-256-GCM with a random 96-bit nonce. The result is
    [version || nonce || ciphertext || tag], with version 1. [context] is the
    associated data, such as ["keystile:credential:<vault id>:<key>"]: the
    result only opens with the same context. *)

val open_ : key -> context:string -> string -> (string, string) result
(** Fails if the key or the context is wrong, or the data was changed. *)

(** {1 The data key and the master password} *)

type wrapped_dek = {
  params : scrypt_params;
  salt : string;  (** 16 bytes. *)
  sealed : string;  (** The DEK sealed with the KEK. *)
}

val wrap_dek : ?params:scrypt_params -> password:string -> string -> wrapped_dek
(** [wrap_dek ~password dek] derives a KEK from the password and a new salt, and
    seals the DEK with it. *)

val unwrap_dek : password:string -> wrapped_dek -> (key, string) result
(** Fails with a wrong password. *)

val rewrap_dek :
  ?params:scrypt_params ->
  password:string ->
  new_password:string ->
  wrapped_dek ->
  (wrapped_dek, string) result
(** Wraps the same data key with a new password, a new salt and [params] (by
    default, the same parameters). Fails with a wrong password. *)

(** {1 Tokens} *)

type token_kind =
  | Ui_session
  | Api
  | Run
      (** Can only create and revoke the proxy sessions of one agent on one
          vault: for [keystile run]. *)
  | Proxy_session
  | Agent
      (** An agent's token for the proxy, on every vault the agent has access
          to: the proxy URL names the vault. *)

val token_prefix : token_kind -> string
(** [ks_ui_], [ks_api_], [ks_run_], [ks_sess_] or [ks_agent_]. *)

val new_token : token_kind -> string
(** The prefix and 256 random bits in base64url. Shown once, never stored. *)

val token_kind : string -> token_kind option
(** The kind of a token, from its prefix. *)

val hash_token : string -> string
(** SHA-256 in hex: what the database stores. *)

(** {1 Passwords} *)

val hash_password : ?params:scrypt_params -> string -> string
(** ["$scrypt$ln=17,r=8,p=1$<salt>$<hash>"], with a random 16-byte salt; salt
    and hash in base64url. *)

val verify_password : string -> hash:string -> bool
(** [verify_password password ~hash]. False for a malformed hash. *)

val needs_rehash : ?params:scrypt_params -> string -> bool
(** Whether a stored hash used other parameters than [params] (the default ones
    by default), so that it can be replaced at the next login. *)
