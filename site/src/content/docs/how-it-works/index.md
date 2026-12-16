---
title: How keystile works
sidebar:
  label: Overview
---

These pages explain what keystile does with a request, a credential and a
login, for anyone who wants to check how it keeps credentials from agents.
To run keystile, see [Deploying keystile](/keystile/deploy/).

## Purpose

An AI agent that calls HTTP APIs needs credentials. An agent that holds a
credential can leak it: in a log, in a prompt, to a malicious page or
package, or to another tool. keystile keeps the credentials out of the
agent's process.

The agent sends its HTTP traffic through keystile's proxy (`HTTPS_PROXY`),
and authenticates to the proxy with a short-lived session token. keystile
matches the destination of each request against the services of a vault,
adds the credential that the service names, and forwards the request. The
agent only ever holds the session token. The token expires, can be revoked,
and works only through the proxy.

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
process and its libraries, and [Data model](/keystile/how-it-works/data-model/)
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
HTTP/2 to the proxy, long-lived agent tokens, reading credential values
back, and a command-line interface for administration. On the command
line, `keystile run-token` manages run tokens. Everything else is managed
with the Web UI, the Web API or Terraform. The full list,
with the reasons, is in
[ADR 001](https://github.com/getkeystile/keystile/blob/main/docs/adr/001-scope-of-the-first-version.md).
