(** keystile's certificate authority: it signs a certificate for each host that
    the proxy intercepts. See step 4 of "Proxy flow" in
    [site/src/content/docs/how-it-works/proxy-flow.md]. *)

type t

val create : now:Ptime.t -> (t, string) result
(** A new CA: an ECDSA P-256 key and a self-signed certificate, valid for 10
    years. *)

val certificate : t -> X509.Certificate.t
val certificate_pem : t -> string

val to_pem : t -> string * string
(** The certificate and the private key, in PEM. *)

val of_pem : cert:string -> key:string -> (t, string) result

val leaf :
  t ->
  now:Ptime.t ->
  string ->
  (X509.Certificate.t * X509.Private_key.t, string) result
(** [leaf t ~now host] is a certificate for [host] (a normalized host name or
    IPv4 address), valid for 7 days or until the CA expires, and its key.
    Certificates are cached per host and renewed a day before they expire. All
    leaves share one key, created with the CA value. *)

val load_or_create :
  Keystile_store.Store.t ->
  Keystile_crypto.Crypto.key ->
  (t, string) result Lwt.t
(** Loads the CA from the database, opening its key with the data key, or
    creates one and stores it with its key sealed. *)
