---
title: OAuth credentials
---

An OAuth credential is a credential whose value is an access token, with a
refresh token and the token endpoint that renews it. Services use it as any
other credential ([ADR 027](https://github.com/getkeystile/keystile/blob/main/docs/adr/027-oauth-credentials-refreshed-when-used.md)).

- **Setting one**: a member of the vault gives the token URL (HTTPS), the
  client ID, how the client authenticates (`none`, `basic` or `post`, with a
  client secret for the last two), the scopes, and a refresh token: `oauth` in
  `PUT /api/v1/vaults/{vault}/credentials/{key}`, or the Web UI. keystile
  refreshes at once with them, and refuses the credential (422,
  `oauth_refresh_failed`) if that fails. The refresh token is asked for each
  time the credential is set, so that a new token URL never receives a
  secret stored for another one. Neither the tokens nor the client secret
  are returned: the list shows the client, the expiry, the last refresh and
  the last error. Setting one needs the `member` role on the vault, as any
  credential does, and is recorded without the secret or the tokens.
- **Connecting one** ([ADR 029](https://github.com/getkeystile/keystile/blob/main/docs/adr/029-connect-oauth-credentials-with-urls-the-owner-gives.md)):
  with `--public-url`, the Web UI also sends the user's browser to the
  provider's authorization URL, which the user gives with the token URL and
  the client; keystile has no list of providers. It goes with
  `response_type=code`, the scopes, a state and a PKCE challenge (S256);
  parameters already in the URL, such as `access_type=offline`, stay. The
  provider sends the browser back to `<public-url>/oauth/callback`, where
  keystile exchanges the code (`grant_type=authorization_code`, with the
  verifier) at the token endpoint, as a refresh is sent, and stores the
  credential as a pasted one, with its authorization URL, so that it can be
  connected again. A provider that gives no refresh token is refused. The
  flow waits up to 10 minutes in `oauth_connect_flows`, sealed with the DEK
  under the SHA-256 of a key in a cookie (`keystile_oauth_connect`,
  `SameSite=Lax`, since the provider sends the browser back from another
  site), and is deleted as it is taken, so that any server finishes it, once.
  It names the user who started it, since the `Strict` session cookie does
  not come back with the browser: starting needs the `member` role on the
  vault, the callback checks again that the user still has it, and the
  credential is recorded as set by that user. At most 10 wait for a user, and 20,000 in
  all; past either, the oldest is dropped. Only the provider's error code
  (one of RFC 6749, section 4.1.2.1, else `other`) is shown; its text, the
  code and the tokens are not logged.

- **When**: the proxy refreshes the access token when a request is about to
  use it and it expires in less than 5 minutes, or in less than half its
  lifetime (from `last_refreshed_at` to `expires_at`) when that is shorter,
  so that a token that lives 5 minutes is not refreshed at each request. An
  access token without a
  known expiry is never refreshed, and there is no refresh in the background
  or on an upstream's `401`: the request body may already be on its way.
- **One at a time**: requests of one server wait for one refresh. Servers
  take a lease in the database (`oauth_credentials.lease_until`, 60
  seconds) with an `UPDATE` at the generation they read; the one that gets
  it asks the endpoint, outside any transaction, and writes the new tokens
  at that generation, which then goes up. The others use the access token
  while it lasts, or wait up to 10 seconds for the new one. A write after
  a user set the credential again changes nothing.
- **The request**: `grant_type=refresh_token` (RFC 6749, section 6), with
  the client ID, the scopes if any, and the client secret in `Authorization:
  Basic` or in the form. HTTPS only, checked as upstreams are (the system
  trust store and the host name), to addresses that the upstream check
  allows (`--allow-private-upstream`). 10 seconds, at most 64 KiB, no
  `HTTP_PROXY`, no redirects.
- **Writing**: the new access token, and the new refresh token if the
  endpoint sent one (else the old one stays). `credentials.updated_at` does
  not change: it is when a user last set the credential, which Terraform
  compares.
- **Failures**: a `5xx`, `408` or `429`, a timeout or a failed connection may
  pass: the access token is used while it lasts, the endpoint is not asked
  again for 30 seconds, and only a request that has no usable access token
  gets `502`. Any other answer (`invalid_grant`, say, which often means the
  grant was revoked) stops the credential: every request from then on gets
  `502`, even while the access token lasts, until a member of the vault sets
  the credential again. The `502` is `credential_refresh_failed` ("credential
  KEY could not be refreshed"), and its log row has the decision `error` and
  the credential's key.
- **What is kept of an answer**: the status and one of the error codes of
  RFC 6749, section 5.2 (`other` for any other), in `last_error` and in the
  server's log. The body and `error_description` are dropped: an endpoint
  may echo a token there.
- **What is left**: an endpoint that rotates refresh tokens and answers, but
  whose answer keystile does not write (the server stops on the way),
  leaves the credential with a refresh token that no longer works. A member of
  the vault sets it again.
