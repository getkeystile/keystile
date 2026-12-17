(** TLS as a client: the one configuration of every connection that keystile
    opens, to upstreams, to OpenID Connect providers and token endpoints, and
    from the command line to the Web API and the proxy.

    ocaml-tls accepts RSA and Diffie-Hellman keys of 1024 bits. This refuses
    what is under 2048 (ADR 048): no DHE cipher suite of TLS 1.2 is offered, so
    that the key exchange is ECDHE or a group of TLS 1.3, and an RSA key of
    {!min_rsa_bits} at least is required of each certificate that the trust
    rests on. *)

val min_rsa_bits : int
(** 2048. *)

val authenticator : X509.Authenticator.t -> X509.Authenticator.t
(** The same, which also refuses an RSA key under {!min_rsa_bits} in the
    server's certificate, in an intermediate that links it to the trust anchor,
    and in the trust anchor itself. A certificate that the server sends and that
    is not needed is not looked at. *)

val config :
  authenticator:X509.Authenticator.t ->
  ?peer_name:[ `host ] Domain_name.t ->
  ?ip:Ipaddr.t ->
  ?alpn_protocols:string list ->
  unit ->
  (Tls.Config.client, [> `Msg of string ]) result
(** [authenticator] is wrapped in {!val-authenticator}. *)

val alert_message : Tls.Packet.alert_type -> string
(** What the server's alert says. For [HANDSHAKE_FAILURE], also that it may have
    no cipher suite that keystile offers. *)

exception Closed
(** The server closed the connection during the handshake, maybe after an alert
    that was lost with it. [Printexc.to_string] says so. *)

val handshake :
  Tls.Config.client ->
  ?host:[ `host ] Domain_name.t ->
  ?ip:Ipaddr.t ->
  Lwt_unix.file_descr ->
  Tls_lwt.Unix.t Lwt.t
(** [Tls_lwt.Unix.client_of_fd], which fails with {!Closed} too. *)

val failure : exn -> string option
(** Why the handshake failed: [Tls_lwt]'s exceptions and {!Closed}. It is one
    line: control characters, which a certificate may hold, are written as
    [%XX]. *)
