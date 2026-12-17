(** Certificate chains and TLS servers for the tests. The keys are made when
    they are first used, and are never written to a file. *)

type key = [ `P256 | `Rsa of int  (** Bits. *) ]

type chain = {
  root : X509.Certificate.t;
  sent : X509.Certificate.t list;
      (** What the server sends: the leaf, then the intermediate. *)
  leaf_key : X509.Private_key.t;
}

val chain :
  ?root:key ->
  ?intermediate:key ->
  ?leaf:key ->
  ?subject:string ->
  string ->
  chain
(** A chain like a public CA's: a root, an intermediate CA that it signs, and a
    certificate for this host from the intermediate. The keys are P-256 by
    default, and the certificate's common name ([subject]) is the host. *)

val forged_subject : string
(** A common name with line breaks and escape sequences, to forge lines of a
    log, and with Japanese text. *)

val check_one_line : string -> unit
(** Fails when an error about {!forged_subject} has a control character, or does
    not keep the Japanese text as it is. *)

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
