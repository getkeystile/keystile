---
title: Why keystile?
---

An AI agent that calls HTTP APIs needs credentials. An agent that holds a
credential can leak it: in a log, in a prompt, to a malicious page or
package, or to another tool. keystile keeps the credentials out of the
agent's process.

The agent sends its HTTP traffic through keystile's proxy, and authenticates
to the proxy with a short-lived session token. keystile adds the credential
to the requests for the hosts that you name in a
[service](/keystile/how-it-works/services/), and refuses other hosts by
default. If the session token leaks, it works only with keystile, until it
expires or you revoke it.

## Compared with keys in the environment

A key in an environment variable or a `.env` file needs no server, and most
tools read it. But the programs that the agent starts inherit the variable,
and can read the file. A key that leaks works from anywhere until you revoke
it, and then you replace it in each place that you copied it to.

With keystile, the key is stored in a vault, encrypted, for all the agents
with access to the vault. You replace it there, and the agents keep running.
The [request log](/keystile/how-it-works/request-log/) shows which agent used
it, and for which request.

## Compared with short-lived tokens

Some APIs issue tokens that last an hour or so, and can do only part of what
your account can. One that leaks is worth less than a key. But the agent
still holds it, it works from anywhere until it expires, and something has to
renew it. And some APIs have only long-lived keys.

You can use both. If the API gives you an OAuth refresh token, keystile can
hold an [OAuth credential](/keystile/how-it-works/oauth-credentials/) and
refresh its access token.

## What the agent can still do

The agent can still use the credential. A service limits the host and the
path of a request, not its method: an agent that may call an API to read can
also delete, if the key allows it. Give keystile keys with few permissions.

An API that shows back what it received can still show the credential to the
agent. The other limits are in
[What keystile does not protect against](/keystile/how-it-works/#what-keystile-does-not-protect-against).

## What it costs

- You run a server. It needs the master password at each start, and while it
  is down, requests through it fail.
- That server holds all the credentials, and decrypts the HTTPS traffic that
  goes through it. The agents must trust its certificate authority (CA).
- By default, a host needs a service before an agent can reach it, even one
  that takes no credential, such as npm's registry. See
  [Hosts without credentials](/keystile/agents/hosts-without-credentials/).
- A tool does not work through it if it
  [ignores `HTTPS_PROXY` or pins its own certificates](/keystile/agents/#other-tools),
  or needs HTTP/2.

## When not to use it

- The agent has to run as the server's OS user. It can then read the master
  password and the database. Getting started runs both as you: before you
  store keys that matter,
  [keep them apart](/keystile/deploy/keep-agents-apart/).
- The credential is not for HTTP, such as an SSH key or a database password.
- The API wants each request signed with the key. keystile puts a key in a
  request, and does not compute signatures.
- You have one script, and a key for it that can do little. A server is then
  more work than the key is worth.

To try it, follow [Getting started](/keystile/start/getting-started/).
