---
title: OAuth credentials
---

An OAuth credential is a credential whose value is an access token. keystile
also keeps a refresh token and the token endpoint that renews it, and
refreshes the access token when a request needs it. Services use an OAuth
credential like any other. For the reasons, see
[ADR 027](https://github.com/getkeystile/keystile/blob/main/docs/adr/027-oauth-credentials-refreshed-when-used.md).

## Setting a credential

A user with the `member` role on the vault sets an OAuth credential in the
Web UI, or with `oauth` in `PUT /api/v1/vaults/{vault}/credentials/{key}`.
They give:

- the token URL, over HTTPS,
- the client ID,
- how the client authenticates: `none`, `basic` or `post`, with a client
  secret for the last two,
- the scopes,
- a refresh token.

keystile refreshes at once with them. If that fails, it refuses the
credential with 422 and `oauth_refresh_failed`.

keystile asks for the refresh token each time the credential is set. So a
token URL that changed never gets a refresh token stored for another one.

Neither the tokens nor the client secret are ever returned. The list of
credentials shows the client, the expiry, the last refresh and the last
error. The [record of changes](/keystile/how-it-works/record-of-changes/)
records the change, without the secret or the tokens.

## Connecting a credential

With `--public-url`, the Web UI can also get the refresh token from the
provider through the browser. The user gives the provider's authorization
URL with the token URL and the client. keystile has no list of providers.
For the reasons, see
[ADR 029](https://github.com/getkeystile/keystile/blob/main/docs/adr/029-connect-oauth-credentials-with-urls-the-owner-gives.md).

1. keystile sends the browser to the authorization URL, with
   `response_type=code`, the scopes, a state and a PKCE challenge (S256).
   Parameters already in the URL, such as `access_type=offline`, stay.
2. The provider sends the browser back to `<public-url>/oauth/callback`.
3. keystile exchanges the code at the token endpoint
   (`grant_type=authorization_code`, with the PKCE verifier), in the same
   way that it sends a refresh.
4. keystile stores the credential as if it had been set by hand, with its
   authorization URL, so that it can be connected again.

A provider that gives no refresh token is refused.

While the browser is at the provider, the flow waits for up to 10 minutes,
encrypted with the data key. A cookie with `SameSite=Lax` ties it to the
browser, because the provider sends the browser back from another site.
Taking the flow deletes it, so any server on the database finishes it, and
only once. At most 10 flows wait for each user, and 20,000 in all. Past
either, the oldest is dropped.

The UI session's cookie is `Strict`, so it does not come back with the
browser. The flow names the user and the UI session that started it instead.
Starting needs the `member` role on the vault. The callback, and then the
write of the credential, check again that the user still has it and that the
UI session has not ended. The credential is recorded as set by that user.

Only the provider's error code is shown: one of RFC 6749, section 4.1.2.1,
or else `other`. Its text, the code and the tokens are not logged.

A [proposal](/keystile/how-it-works/proposals/#oauth-slots) can give the
URLs and the client, and the person who approves connects it. That flow
sets no cookie: see
[Approving with an OAuth slot](/keystile/how-it-works/proposals/#approving-with-an-oauth-slot).

## When the token is refreshed

The proxy refreshes the access token when a request is about to use it and
it expires in less than 5 minutes. When half the token's lifetime is
shorter than that, the proxy uses half its lifetime instead. So a token
that lives 5 minutes is not refreshed at every request.

An access token without a known expiry is never refreshed. There is no
refresh in the background, and none on an upstream's `401`, because the
request body may already be on its way.

## Refreshing from several servers

The requests of one server wait for one refresh. Across servers on one
database, keystile takes a lease of 60 seconds in the database before it
asks the endpoint. The server that gets the lease asks the endpoint, outside
any transaction, and writes the new tokens. The other servers use the
access token while it lasts, or wait up to 10 seconds for the new one.

Each refresh, failed refresh and setting by a user raises a generation
number. A server writes its new tokens only at the generation it read. So
the result of a refresh that started before a user set the credential again
changes nothing.

## The refresh request

keystile sends `grant_type=refresh_token` (RFC 6749, section 6), with the
client ID, the scopes if any, and the client secret, in
`Authorization: Basic` or in the form.

The request goes over HTTPS only, and is checked as upstreams are: the
system trust store, the host name, and the addresses that
`--allow-private-upstream` allows. It takes at most 10 seconds and 64 KiB,
ignores `HTTP_PROXY`, and follows no redirects.

keystile writes the new access token, and the new refresh token if the
endpoint sent one. Otherwise the old refresh token stays. A refresh does not
change when the credential was last set, which is what Terraform compares.

## Failures

Some failures may pass: a `5xx`, `408` or `429`, a timeout, or a failed
connection. keystile then uses the access token while it lasts, and does
not ask the endpoint again for 30 seconds. Only a request that has no usable
access token gets 502.

Any other answer stops the credential. `invalid_grant`, for example, often
means that the grant was revoked. Every request from then on gets 502, even
while the access token lasts, until a user with the `member` role sets the
credential again.

The 502 is `credential_refresh_failed` ("credential KEY could not be
refreshed"). Its row in the request log has the decision `error` and the
credential's key.

keystile keeps the status of an answer, and one of the error codes of RFC
6749, section 5.2, or else `other`. They go to the credential's last error
and to the server's log. The body and `error_description` are dropped,
because an endpoint may echo a token there.

## A refresh token that is lost

Some endpoints rotate the refresh token at each refresh. If such an
endpoint answers, but keystile stops before it writes the answer, the
credential is left with a refresh token that no longer works. A user with
the `member` role on the vault then sets the credential again.
