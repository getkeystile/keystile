---
title: Proposals
---

An agent whose request was refused can propose what it needs
([ADR 030](https://github.com/getkeystile/keystile/blob/main/docs/adr/030-agents-propose-and-people-approve-in-the-web-ui.md)).
When the vault takes proposals, the refusal and `GET /api/v1/session` have
`proposals_url`, an absolute URL built from `--public-url`, else the Web
API's address; an agent under `keystile run` proposes at
`$KEYSTILE_ENDPOINT/api/v1/session/proposals`, since the server cannot know
the address the agent reaches it at.
`POST /api/v1/session/proposals` with its session token takes `services`
(service bodies, as for the Web API), `credentials` (slots: `key`,
`description`, `obtain_url`, `obtain_instructions`) and `message`. A slot
takes no value (422); the person who approves enters it. Each service is
checked like any other, without `enabled` and the substitution fields, which
only a person sets (422), and without the rule of another service (409).
Every credential key it uses must exist in the vault or have a slot.
Services and slots that use an OAuth credential are refused. From these
errors an agent can learn the vault's key names and which are OAuth, never a
value: key names are not secret, and a proposal that sends an existing key
to a new place is what the approval page warns about.

A proposal waits for 24 hours, then is `expired`; at most 10 services and
10 slots each, 5 waiting per agent and 20 per vault (409 beyond). Only an
agent's session token may propose, on its own vault; an API token or a run
token gets 403. A vault member reads the vault's proposals with
`GET /api/v1/vaults/{vault}/proposals`; approving happens only in the Web
UI, and there are no approval tokens. A vault with `proposals_enabled` off
refuses proposals with 403; a vault managed with Terraform should turn it
off, since an approved proposal changes services outside the state.

**Approving.** A member of the vault opens the proposal on its Proposals tab.
The page shows each service next to the one of the same name, every setting
as a row (the auth's headers and keys, substitutions and Enabled too, so a
substitution that approving removes shows), with the host in ASCII and its
registrable domain in bold, and what the agent wrote (message, description,
where to get a key) in a frame of its own, as text, never as a link. A
service needs its box checked when it (a) sends an existing credential to a
destination that no service with it covers (the same host, the same port,
and a path inside the other's), (b) is more specific than another service
and takes over some of its requests, (c) moves a service to another host or
port, (d) has no credential in a `deny` vault, or (e) changes how a service
sends an existing credential: the kind of auth, a header name, the prefix
or a template (`lib/core/proposal_check.ml`). The person enters the value
of each slot there. The form carries a hash of the proposal's status, the
vault's policy and the times of its services and credentials; on approval,
one transaction checks the hash (the page is shown again if anything
changed), checks every service as when a person sends it, sets the
credentials, creates or replaces the services by name (a replaced service
stays enabled or disabled as it was), and marks the proposal approved.
Every record it writes carries `proposal_id`. A vault that stopped taking
proposals keeps those that wait: they can be rejected, not approved.
Rejecting keeps an optional reason of at most 500 characters, which the
agent can read.
