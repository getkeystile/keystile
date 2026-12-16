---
title: Connect OAuth credentials
---

An OAuth credential is an access token that keystile refreshes before it
expires. You can connect one in the Web UI through the provider's consent
page, or add one from a refresh token that you already have, with
**Add an OAuth credential** in the Web UI or with the Web API. For how the
refreshes work, see [OAuth credentials](/keystile/how-it-works/oauth-credentials/).

## Before you begin

- A vault, such as `main`.
- The provider's authorization URL and token URL, from its documentation.
- For the Web API, the shell variables `API` and `AUTH` with your API
  token. You make them in the Web API path of
  [Getting started](/keystile/start/getting-started/#with-the-web-api).

## Connect one in the Web UI

1. Start the server with `--public-url` (or `KEYSTILE_PUBLIC_URL`), the
   address that browsers use, such as `https://keystile.example.com`.
2. On the vault's **Credentials** tab, select **Connect with a provider**.
   The button is there only with `--public-url`.
3. Copy the **Redirect URL** from the form. It is
   `https://keystile.example.com/oauth/callback`.
4. At the provider, create a client with that redirect URL.
5. Fill in the form:
   - **Key**: the credential's name, such as `GOOGLE_TOKEN`.
   - **Authorization URL**: the provider's authorization endpoint. Add the
     parameters it needs to give a refresh token, such as Google's
     `access_type=offline&prompt=consent`.
   - **Token URL**: the provider's token endpoint.
   - **Client ID**, **Client authentication** and **Client secret**: from
     the client of step 4.
   - **Scopes**, if the provider needs them.
6. Select **Connect**. Your browser goes to the provider, and comes back
   after you consent.

If the provider gives no refresh token, keystile says so. Check that the
authorization URL asks for offline access.

## Add one with the Web API

Use this when you already have a refresh token. The example adds a Google
access token as `GOOGLE_TOKEN`.

1. Read the client secret into a shell variable. Paste the client secret
   and press Enter. Nothing is shown.

   ```sh
   read -rs CLIENT_SECRET
   ```

   Then read the refresh token. Paste the refresh token and press Enter.
   Nothing is shown.

   ```sh
   read -rs REFRESH_TOKEN
   ```

2. Set the credential. keystile refreshes the access token once to check
   what you gave it, and keeps the refresh token encrypted. The command
   assumes that the values hold no `"` or `\`, as client secrets and
   refresh tokens usually do not.

   ```sh
   printf '{"oauth": {"token_url": "https://oauth2.googleapis.com/token",
     "client_id": "1234.apps.googleusercontent.com", "token_auth": "post",
     "client_secret": "%s", "refresh_token": "%s"}}' \
     "$CLIENT_SECRET" "$REFRESH_TOKEN" |
     curl -H "$AUTH" -X PUT -d @- $API/vaults/main/credentials/GOOGLE_TOKEN
   unset CLIENT_SECRET REFRESH_TOKEN
   ```

   It prints nothing when it succeeds. When the provider refuses the
   refresh, keystile refuses the credential:

   ```
   {"error":"oauth_refresh_failed","message":"the token endpoint did not refresh: HTTP 401 invalid_client"}
   ```

When you are done, `unset TOKEN AUTH`, or close the shell.

With Terraform, use the `oauth` block of
[keystile_credential](https://github.com/getkeystile/keystile/blob/main/terraform-provider-keystile/docs/resources/credential.md).
