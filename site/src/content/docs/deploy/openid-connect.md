---
title: Log in with an OpenID Connect provider
---

Users can log in to the Web UI with a provider such as Google, Authentik,
Keycloak or Pocket ID, as well as with passwords. How it works is in
[Authentication and permissions](/keystile/how-it-works/authentication/#openid-connect).

1. At the provider, create a client (an application) with the redirect URI
   `<public-url>/oidc/callback`, such as
   `https://keystile.example.com/oidc/callback`, and the scopes `openid` and
   `email`.
2. Start the server with the provider's issuer, exactly as its
   `/.well-known/openid-configuration` gives it (a trailing slash matters):

   - Authentik: `https://<host>/application/o/<slug>/`, with the slash.
   - Pocket ID: its `APP_URL`, such as `https://id.example.com`.
   - Keycloak: copy `issuer` from
     `https://<host>/realms/<realm>/.well-known/openid-configuration`.

   ```sh
   keystile server --secure-cookies \
     --public-url https://keystile.example.com \
     --oidc-issuer https://accounts.google.com \
     --oidc-client-id <client ID> \
     --oidc-client-secret-file ${CREDENTIALS_DIRECTORY}/oidc-client-secret \
     --oidc-name Google
   ```

   Keep the secret file like the master password's: with the
   [systemd unit](/keystile/deploy/systemd/), add
   `LoadCredential=oidc-client-secret:/etc/keystile/oidc-client-secret`. Or
   use `KEYSTILE_OIDC_CLIENT_SECRET`. A public client
   needs no secret. `--oidc-ca-file` trusts a private CA for the provider.
3. Link each user: they log in with their password and press "Link a ...
   account" on the account page, or an owner creates a link URL for them
   on the Users page (it works once, for 24 hours). Identities that are not
   linked cannot log in; keystile never creates users.

`--no-password-login` then turns passwords off for every user, owners too,
in the login form and for HTTP Basic on `POST /api/v1/tokens`, so link
every user first. If the provider fails, restart the server without
`--no-password-login` (or `KEYSTILE_NO_PASSWORD_LOGIN`) and log in with a
password.
