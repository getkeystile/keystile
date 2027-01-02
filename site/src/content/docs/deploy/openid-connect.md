---
title: Log in with an OpenID Connect provider
---

Users can log in to the Web UI with a provider such as Google, Authentik,
Keycloak or Pocket ID, as well as with passwords. For how it works, see
[OpenID Connect](/keystile/how-it-works/authentication/#openid-connect).

## Before you begin

- keystile behind a reverse proxy with HTTPS, as in
  [Put keystile on the network](/keystile/deploy/network/). The examples use
  `https://keystile.example.com`.
- An account at the provider that can create clients.

## Set up the provider

1. At the provider, create a client (an application) with the redirect URI
   `https://keystile.example.com/oidc/callback`, and the scopes `openid` and
   `email`.
2. Find the provider's issuer. Give it exactly as its
   `/.well-known/openid-configuration` gives it. A trailing slash matters.

   | Provider | Issuer |
   |---|---|
   | Google | `https://accounts.google.com` |
   | Authentik | `https://<host>/application/o/<slug>/`, with the slash |
   | Pocket ID | Its `APP_URL`, such as `https://id.example.com` |
   | Keycloak | `issuer` from `https://<host>/realms/<realm>/.well-known/openid-configuration` |

3. Save the client secret in a file readable only by keystile, as you did
   the [master password file](/keystile/deploy/first-start/#create-the-master-password-file).
   A public client has no secret. Skip this step for one.
4. Start the server with the provider's details:

   ```sh
   keystile server --secure-cookies \
     --public-url https://keystile.example.com \
     --oidc-issuer https://accounts.google.com \
     --oidc-client-id <client ID> \
     --oidc-client-secret-file /etc/keystile/oidc-client-secret \
     --oidc-name Google
   ```

   With the [systemd unit](/keystile/deploy/systemd/), pass the secret file
   as a credential, with
   `LoadCredential=oidc-client-secret:/etc/keystile/oidc-client-secret`.
   Then give `--oidc-client-secret-file ${CREDENTIALS_DIRECTORY}/oidc-client-secret`.

   `KEYSTILE_OIDC_CLIENT_SECRET` works too. keystile empties the variable
   after reading it. For a provider with a private CA, add `--oidc-ca-file`.

## Link each user

By default, keystile never creates users. An identity that is not linked to
a user cannot log in. Link each user in one of two ways:

- The user logs in with their password, and selects
  **Link a Google account** on their **Account** page.
- An owner opens the user's page from the **Users** page, selects
  **Create link URL**, and sends the user the URL. It works once, for 24
  hours. It stops working when an owner revokes it on the same page, and when
  whoever created it changes their password, revokes an API token, has an
  account unlinked or is no longer an owner.

## Create users at their first login

If the provider already decides who is on the team, keystile can create
each member's user at their first login instead. The provider must put a
claim in the ID token that only the team has, such as `groups` with
`keystile-users`. Add both flags:

```sh
keystile server ... \
  --oidc-create-users \
  --oidc-create-users-claim groups=keystile-users
```

Or set `KEYSTILE_OIDC_CREATE_USERS=true` and
`KEYSTILE_OIDC_CREATE_USERS_CLAIM`. keystile refuses to start with
`--oidc-create-users` alone, because every account at the provider would get
a user.

- The new user has the role `no-access`, and sees no vault until a vault
  admin adds them. They can create their own API tokens.
- The user's email is the ID token's `email`. The member must have one that
  is not marked unverified and that no other user has. Otherwise no user is
  created, and an owner adds them as above.
- Each creation is in the [record of changes](/keystile/how-it-works/record-of-changes/)
  as `user.create`.
- The claim is checked only when the user is created. When someone leaves
  the team, first take them out of the group at the provider, then delete
  their user. Deleted first, the user is created again at their next login.
- If users can change their own email at the provider, and its ID tokens
  have no `email_verified`, someone on the team can take a teammate's email
  first. Before you add a created user to a vault, open their page from the
  **Users** page and check that the subject, under the email of their linked
  account, is your teammate's at the provider.

The value may have spaces and letters other than ASCII, such as
`"groups=開発チーム"`, but no control characters. It must match the claim
byte for byte.

Some providers leave groups out of the ID token unless they are asked for.
Keycloak needs a group mapper with **Add to ID token** on, for example. The
mapper gives the full path of each group, such as `/keystile-users`, by
default. Turn **Full group path** off, or write
`--oidc-create-users-claim groups=/keystile-users`.
For how keystile compares the claim, see
[OpenID Connect](/keystile/how-it-works/authentication/#creating-users-at-their-first-login).

## Confirming actions

Some actions in the Web UI ask the user to
[confirm it is them](/keystile/how-it-works/web-ui/#confirming-it-is-you).
A user with a linked account can do it by logging in at the provider again.
keystile asks with `prompt=login` and `max_age=0`, and needs `auth_time` in
the ID token. With a provider that does not give it, keystile says so, and
users confirm with their password, so keep passwords on. If the server runs
with `--no-password-login`, restart it for a while without it, and let a
user with a password do the action.

## Turn off passwords

`--no-password-login` turns passwords off for every user, owners too. It
turns them off in the login form, and for HTTP Basic on
`POST /api/v1/tokens`.

:::caution
Link every user before you turn passwords off. If the provider fails,
restart the server without `--no-password-login` (or
`KEYSTILE_NO_PASSWORD_LOGIN`), and log in with a password.
:::
