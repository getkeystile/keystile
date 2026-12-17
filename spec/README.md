# TLA+ specification

`Keystile.tla` models the rules of the proxy described in
[How keystile works](../site/src/content/docs/how-it-works/index.md): users change credentials,
services, the unmatched host policy, grants, the members of vaults,
sessions and agent tokens, while agents open
connections and send requests, in any interleaving. `MC.tla` and `MC.cfg` give the model
that CI checks with TLC.

Invariants:

- `ForwardAllowed`: a request is forwarded only when, at that moment, its
  session or agent token is active, its agent has access to the vault, and
  either an enabled service of the vault matches it and uses the credential
  that is sent (which exists), or no credential is sent and the policy is
  `passthrough` or an enabled service matches. The user who made a session
  is also a member of the vault. An agent token goes with the vault that the
  proxy URL names, and needs no member: the grant is checked on each
  request.
- `MostSpecific`: the service whose credential a forwarded request carries is
  the most specific of the vault's services that match the request, enabled
  or not. A request that no service matches carries no credential and is
  forwarded only with `passthrough`. So a less specific service never wins,
  and a disabled service never lets a request fall back to another one.
- `UniqueMatch`: matching selects at most one service.
- `CredentialsResolve`: every credential that a service uses exists.
- `SessionsNeedGrant`: an active session's agent has access to its vault.
  Removing a grant ends the sessions of the pair, so granting it again does
  not bring them back.
- `SessionsNeedMember`: the user who made an active session is a member of
  its vault. Removing the member ends the sessions that the user made there,
  so adding the member again does not bring them back.
- `TypeOK`.

The model has two vaults, one agent, one user, two credentials, one session (on the
first vault), one agent token (used with either vault), five services (one of them with the same rule as another, to
exercise the check when saving), one connection, an allowed and an unrelated
host, and two paths. Ports, time and encryption are left out; see the
comment at the top of `Keystile.tla`. Path prefixes are modelled as whole
segments, as a prefix that ends with `/` behaves; keystile compares bytes, so
`/api` would also match `/apix`.

Run it from the repository root:

```sh
nix develop -c tlc -workers auto -config spec/MC.cfg spec/MC.tla
```

It explores about 12.3 million distinct states, in about six minutes with
ten workers.

To check that the invariants are not vacuous, each of these changes to
`Keystile.tla` makes TLC report a violation:

| Change | Violated invariant |
|---|---|
| `Request` does not check the session again (only `Connect` does) | `ForwardAllowed` |
| `Request` uses a disabled service | `ForwardAllowed` |
| `Request` skips a disabled service and uses the next most specific one | `MostSpecific` |
| `Request` ranks services by path prefix only | `MostSpecific` |
| `CreateService` does not refuse a second service with the same rule | `UniqueMatch` |
| `DeleteCredential` does not refuse a credential in use | `CredentialsResolve` |
| `RemoveGrant` leaves the sessions of the pair active | `SessionsNeedGrant` |
| `RemoveMember` leaves the user's sessions on the vault active | `SessionsNeedMember` |
| `Usable` does not check an agent token's grant | `ForwardAllowed` |
| (added invariant) no credential is ever forwarded | violated, so forwarding with a credential is reachable |
