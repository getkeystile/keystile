---
title: How keystile works
sidebar:
  label: Overview
---

These pages explain what keystile does with a request, a credential and a
login, for anyone who wants to check how it keeps credentials from agents.
To run keystile, see [Deploy keystile](/keystile/deploy/).

## Purpose

keystile keeps credentials out of an agent's process: the agent holds a
session token, and keystile adds the credential to the agent's requests. For
the problem this solves, and when not to use it, see
[Why keystile?](/keystile/start/why-keystile/).

## The pages

Read these in order to follow a request and the keys that protect it:

1. [Proxy flow](/keystile/how-it-works/proxy-flow/): what happens to one
   request, from the agent's `CONNECT` to the upstream.
2. [Services](/keystile/how-it-works/services/): which requests get which
   credential, and where a credential may go.
3. [Authentication and permissions](/keystile/how-it-works/authentication/):
   users and roles, sessions, run tokens and OpenID Connect.
4. [Encryption and keys](/keystile/how-it-works/encryption/): what is
   encrypted, and with which key.

Then, by topic:

- [Request log](/keystile/how-it-works/request-log/): what is kept of each
  request that goes through the proxy.
- [Record of changes](/keystile/how-it-works/record-of-changes/): who
  changed what, through the Web API and the Web UI.
- [Proposals](/keystile/how-it-works/proposals/): how an agent asks for a
  service, and how a person approves it.
- [OAuth credentials](/keystile/how-it-works/oauth-credentials/): access
  tokens that keystile refreshes.
- [Web UI](/keystile/how-it-works/web-ui/): its pages, and how it works
  without JavaScript.
- [Limits on connections](/keystile/how-it-works/limits/): the limits and
  timeouts of both listeners.

For contributors, [Components](/keystile/how-it-works/components/) shows the
process and its libraries,
[Why OCaml?](/keystile/start/why-keystile/#by-the-way-why-ocaml) gives the
reasons for the language, and [Data model](/keystile/how-it-works/data-model/)
lists the tables.

## What keystile does not protect against

- An agent that runs as the server's OS user can read the master password
  and the database. Run agents as another user. See
  [Keep agents apart from the server](/keystile/deploy/keep-agents-apart/).
- An agent can read any token that `keystile run` holds, so `keystile run`
  takes only a run token. See
  [Run tokens](/keystile/how-it-works/authentication/#run-tokens).
- An upstream that shows back what it received can show a credential to the
  agent. See
  [Why placeholders are limited](/keystile/how-it-works/services/#why-placeholders-are-limited).
- In a `passthrough` vault, the agent can send what it reads to any host.
  See [Hosts without credentials](/keystile/agents/hosts-without-credentials/).
- Secrets in the server's memory are not wiped. See
  [Encryption and keys](/keystile/how-it-works/encryption/#memory).
- Whoever can write to the database can change or delete the record of
  changes. See
  [Record of changes](/keystile/how-it-works/record-of-changes/#retention).

To report a vulnerability, see
[SECURITY.md](https://github.com/getkeystile/keystile/blob/main/SECURITY.md).
The proxy's rules are also written as a TLA+ specification, in
[spec/](https://github.com/getkeystile/keystile/blob/main/spec/README.md).

## Left out

These features are left out on purpose: WebSocket frame substitution,
HTTP/2 to the proxy, reading credential values back, and a command-line
interface for administration. On the command line, `keystile run-token`
manages run tokens. Everything else is managed with the Web UI, the Web API
or Terraform. The full list, with the reasons, is in
[ADR 001](https://github.com/getkeystile/keystile/blob/main/docs/adr/001-scope-of-the-first-version.md).
