---
title: Connect OAuth credentials
---

Start the server with `--public-url` (or `KEYSTILE_PUBLIC_URL`) to connect
OAuth credentials from the Credentials tab, besides pasting a refresh token.
At the provider, create a client with the redirect URL
`<public-url>/oauth/callback`. In the form, give the provider's authorization
URL and token URL, from its documentation; add the parameters it needs to give
a refresh token to the authorization URL, such as Google's
`access_type=offline&prompt=consent`. How it works is in
[OAuth credentials](/keystile/how-it-works/oauth-credentials/).
