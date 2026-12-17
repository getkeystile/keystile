# ADR 048: Refuse RSA and Diffie-Hellman keys under 2048 bits when keystile connects with TLS

- Status: Accepted
- Date: 2026-12-17

## Context

ocaml-tls ([ADR 007](007-ocaml-tls.md)) accepts RSA and Diffie-Hellman keys of 1024 bits, and has no option to raise that. NIST SP 800-131A asks for 2048, and so does the OpenSSF Best Practices criterion `crypto_keylength`. keystile's own keys ([ADR 008](008-x509-and-ecdsa-p256.md)) are long enough; the keys of the servers it connects to were not checked.

## Decision

Every TLS connection that keystile opens (upstreams, OpenID Connect providers, token endpoints, the Web API from the command line) uses one configuration, `Client_tls`. It offers no `DHE` cipher suite of TLS 1.2, which leaves ECDHE and TLS 1.3, whose named groups start at 2048 bits; and it wraps the authenticator to refuse an RSA key under 2048 bits in the server's certificate, in an intermediate on the path that was verified, and in the trust anchor. The trust anchor counts because its key verifies the signature on the next certificate: whoever breaks it can issue any certificate, however it came to be trusted. OpenSSL checks it too, at its default security level.

## Alternatives

- Check the size of the group in a DHE handshake: ocaml-tls does not show the group before it is used.
- Trust a short root because the operator chose it: the system's store is not chosen key by key.
- A flag to allow short keys: the criterion asks that they can be switched off, and a server with such a key can get a new certificate.

## Consequences

- An upstream with an RSA key under 2048 bits in its chain, or that takes only DHE over TLS 1.2, gets 502 with the reason in the answer and the request log.
- A certificate that the server sends but that the verified path does not need is not checked, so an old cross-signed one does no harm.
