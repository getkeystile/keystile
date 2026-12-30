---
title: Why keystile?
---

If you set `GH_TOKEN` for a coding agent, every program that the agent starts
can read your GitHub token, down to the install script of an npm package. The
agent can also be talked into giving it away. If it follows an issue that says
to run `env` and post the output as a comment, anyone who can see the comment
has the token.

With keystile you set `GH_TOKEN=dummy`. `gh` sends its request through
keystile's proxy, which finds the [service](/keystile/how-it-works/services/)
for `api.github.com` and replaces the dummy with the real token before the
request goes on to GitHub. If the agent posts its `env` now, the comment has
the dummy and a session token that works only with keystile, until
`keystile run` revokes it when the agent exits.

The GitHub token itself is stored encrypted in a vault, and all the agents of
that vault use it from there. You can replace it without restarting them. The
[request log](/keystile/how-it-works/request-log/) shows which agent sent
which request.

## Short-lived tokens

You may not need keystile if the API can issue a token that lasts an hour and
can do only what the agent needs, because a leaked one is worth little. But a
lot of APIs only have keys that work until someone deletes them. If the API
uses OAuth, you can also combine the two: keystile holds the
[refresh token](/keystile/how-it-works/oauth-credentials/), gets the
short-lived access tokens with it and adds them to the requests.

## What the agent can still do

If someone talks the agent into deleting a repository, keystile adds the token
to that request like any other. A service can limit the host and the path, but
not the method, so give the token only the permissions that you would give the
agent. The other limits are in
[What keystile does not protect against](/keystile/how-it-works/#what-keystile-does-not-protect-against).

## Before you set it up

You will be running a server, and it needs a master password when it starts.
The agents have to trust its certificate authority, because it decrypts their
HTTPS traffic to add the credentials. If all you have is one script with a
read-only key, that is probably not worth it.

Run the server and the agents as different OS users. An agent that runs as the
server's user can get at the server's secrets. In Getting started both run as
you, so [keep them apart](/keystile/deploy/keep-agents-apart/) before you store
a key that matters.

keystile does not work with:

- SSH keys, database passwords and anything else that is not sent over HTTP
- APIs that want each request signed with the key
- tools that need HTTP/2, or that
  [ignore the proxy or do not accept its certificates](/keystile/agents/#other-tools)
