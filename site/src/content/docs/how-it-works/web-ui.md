---
title: Web UI
---

Dream serves HTML that the server renders with `lib/web/html.ml`, which
escapes every text and attribute value; htmx swaps fragments for forms,
deletions and the log. htmx, the stylesheet (`lib/web/assets/style.css`),
a small script (`lib/web/assets/ui.js`) and the icons
([docs/brand](https://github.com/getkeystile/keystile/blob/main/docs/brand/README.md)) are served by keystile itself
(embedded in the binary, at names that change with their content), not from
a CDN. No JavaScript build step and no web fonts. Every page works without
JavaScript: menus are `<details>`, the mobile side bar is a checkbox, and a
form that creates something opens at its `#anchor`. With JavaScript, htmx
(`hx-boost`) loads newer log rows every 10 seconds, and `ui.js` closes menus,
copies values, and asks before deletions in a dialog.
Every response has `X-Frame-Options: DENY` and `Content-Security-Policy:
frame-ancestors 'none'`, so that no other page, not even one on another port
of the same host, can frame the UI and have a person click in it.

The side bar has the vault group (a switch between vaults that keeps the tab,
then Services, Credentials, Access, Log, Members, Proposals with the number of pending ones, Activity, Vault settings) and the General group
(All vaults, Agents, Users, Audit, Settings), without the pages that the user's
role does not allow. The account menu at the top right has
the account page, the language, the theme and logging out.

The UI is in English and Japanese. A page is in the language chosen in the
account menu, or under the login form (kept in a cookie), else the best match
in the browser's `Accept-Language`, else English. The theme is light or dark
as chosen there (kept in the `keystile_theme` cookie), else it follows the
OS. Each language's words are a record
in `lib/web/i18n.ml`, so a language that lacks a message does not compile.
Messages that come from the store or from the validation shared with the Web
API are shown as they are, in English.

| Screen | Contents |
|---|---|
| Log in | The provider's button, and email and password unless turned off. |
| Link | For a link URL: the code from after `#`, which `ui.js` fills in, and a button to the provider. |
| All vaults | List with the number of services, credentials and agents of the vaults one is a member of; for an owner, the others too, marked as not joined; create a vault; join or delete one from its ⋯ menu. |
| Join | For an owner who opens a vault it is not a member of: a button to join as its admin. |
| Vault | Tabs: Services (list, create, edit, enable, disable, delete), Credentials (keys, set, delete; values cannot be read; OAuth credentials pasted or connected through the provider), Access (which agents have access, add, remove), Log (filters, newer rows loaded with htmx), Members (add, change the role, remove), Proposals (for members: the list, and a proposal's page to approve or reject it, see [Proposals](/keystile/how-it-works/proposals/)), Activity (the vault's record of changes, for admins), Vault settings (unmatched host policy, proposals, rename, delete). |
| Service form | Host, port (empty means HTTPS on 443 only), path prefix, auth type with the fields of that type, substitutions and the headers and query parameters where they are replaced, enabled. Credential keys are chosen from the vault's keys. A new service can start from a template of the catalog, which fills the form and links the provider's document. |
| Agents | List; create an agent; delete one from its ⋯ menu or its page; an agent's vaults and active sessions; create a session (the token and the environment are shown once); revoke; run tokens (create, shown once; revoke). |
| Users | Users, their roles and their linked accounts; create (with a role), change the role, delete, create a link URL (shown once), unlink. |
| Account | Change password; API tokens (create, shown once; revoke); linked accounts (link, unlink). |
| Audit | The record of changes, filtered by who, what and on what. |
| Settings | Master password change, log retention, the record's retention, CA certificate download. |
