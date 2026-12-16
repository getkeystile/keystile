---
title: Proposals
---

An agent whose request was refused can propose the services it needs, and
the credentials they use, without their values. A user with the `member`
role on the vault reviews the proposal in the Web UI, enters the values, and
approves or rejects it. Approving creates the services.

Proposals let an agent find out what it is missing without ever holding a
credential. For the reasons, see
[ADR 030](https://github.com/getkeystile/keystile/blob/main/docs/adr/030-agents-propose-and-people-approve-in-the-web-ui.md).

## Where an agent proposes

When the vault takes proposals, the proxy's refusal (`host_not_allowed`) and
`GET /api/v1/session` include `proposals_url`. It is an absolute URL, built
from `--public-url`, or else from the address that the Web API listens on,
with `0.0.0.0` turned into `127.0.0.1`.

The server cannot know the address at which an agent reaches it. So an
agent under `keystile run` reads `proposals_url` only as a sign that the
vault takes proposals. It proposes at
`$KEYSTILE_ENDPOINT/api/v1/session/proposals`, as the `keystile-agent`
skill and `keystile doctor` do. `--public-url` therefore only needs to be an
address that browsers reach.

## Sending a proposal

The agent sends `POST /api/v1/session/proposals` with its session token.
The body has:

- `services`: service bodies, as for the Web API.
- `credentials`: slots for the credentials that the services need, each
  with `key`, `description`, `obtain_url` and `obtain_instructions`.
- `message`: a note for the person who reviews it.

A slot takes no value, and one with a value is refused with 422. The person
who approves enters it.

keystile checks each service like any other, and also refuses:

- `enabled` and the substitution fields, which only a person sets (422).
- a service with the same host, port and path prefix as another service of
  the vault (409). Approving would fail on it anyway.
- a credential key that neither exists in the vault nor has a slot.

Services and slots that use an OAuth credential are refused.

From these errors, an agent can learn the vault's key names and which keys
are OAuth, never a value. Key names are not secret. A proposal that sends an
existing key to a new place is what the approval page warns about.

## Limits

- Only an agent's session token may propose, on its own vault. An API token
  or a run token gets 403.
- A proposal has at most 10 services and 10 slots (422 beyond).
- At most 5 proposals wait for each agent, and 20 for each vault. One more
  gets 409.
- A proposal waits for 24 hours. Then it is `expired`.

A user with the `member` role reads the vault's proposals with
`GET /api/v1/vaults/{vault}/proposals`. Approving happens only in the Web
UI, and there are no approval tokens.

## Approving

A user with the `member` role on the vault opens the proposal on the
vault's **Proposals** tab. The page shows:

- each service next to the existing one of the same name, every setting as
  a row: the auth's headers and keys, the substitutions, and whether it is
  enabled. So a substitution that approving removes shows too.
- the host in ASCII, with its registrable domain in bold.
- what the agent wrote (the message, descriptions, where to get a key) in a
  frame of its own, as text, never as a link.

The person enters the value of each slot. A service needs its box checked
before it can be approved when the service:

- (a) sends an existing credential to a host, port or path that no service
  with that credential covers yet.
- (b) is more specific than another service, and takes over some of its
  requests.
- (c) moves an existing service to another host or port.
- (d) has no credential, in a `deny` vault.
- (e) changes how a service sends an existing credential: the auth type, a
  header name, the prefix or a template.

The form carries a hash of the proposal's status, the vault's policy, and
the times of its services and credentials. On approval, one transaction:

1. checks the hash, and shows the page again if anything changed,
2. checks every service, as when a person sends it,
3. sets the credentials,
4. creates or replaces the services by name. A replaced service stays
   enabled or disabled as it was.
5. marks the proposal approved.

Every record of changes that it writes carries the `proposal_id`.

## Rejecting

Rejecting keeps an optional reason of at most 500 characters, which the
agent can read.

## Turning proposals off

A vault with **proposals** off in its settings (`proposals_enabled`)
refuses new proposals with 403. The proposals that already wait can be
rejected, not approved.

Turn proposals off for a vault that you manage with Terraform. An approved
proposal changes services outside the Terraform state.
