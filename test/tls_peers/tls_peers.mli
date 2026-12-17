(** Certificate chains and TLS servers for the tests. The keys are made when
    they are first used, and are never written to a file. *)

type key = [ `P256 | `Rsa of int  (** Bits. *) ]

type chain = {
  root : X509.Certificate.t;
  sent : X509.Certificate.t list;
      (** What the server sends: the leaf, then the intermediate. *)
  leaf_key : X509.Private_key.t;
}

val chain : ?root:key -> ?intermediate:key -> ?leaf:key -> string -> chain
(** A chain like a public CA's: a root, an intermediate CA that it signs, and a
    certificate for this host from the intermediate. The keys are P-256 by
    default. *)

type peer = { tls : Tls.Config.server; trusted : X509.Certificate.t }

val serve :
  ?ciphers:Tls.Ciphersuite.ciphersuite list ->
  ?version:Tls.Core.tls_version * Tls.Core.tls_version ->
  ?signature_algorithms:Tls.Core.signature_algorithm list ->
  chain ->
  peer

val cases :
  host:string ->
  (string * (unit -> peer) * [ `Accepted | `Refused of string ]) list
(** The servers that keystile connects to, and those that it refuses, with a
    part of the error. *)
