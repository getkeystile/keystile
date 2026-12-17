---
title: Web UI
---

The Web UI is HTML that the server renders, for people who manage vaults,
agents and users. Every page works without JavaScript, and nothing is loaded
from a CDN.

## Pages and scripts

Dream serves HTML that the server renders with `lib/web/html.ml`, which
escapes every text and attribute value. keystile serves htmx, the
stylesheet, a small script (`ui.js`) and the icons itself. They are embedded
in the binary, at names that change with their content. There is no
JavaScript build step, and there are no web fonts.

Without JavaScript, menus are `<details>`, the side bar on mobile is a
checkbox, and a form that creates something opens at its `#anchor`.

With JavaScript:

- htmx turns links and forms into partial updates (`hx-boost`), and swaps
  fragments for forms and deletions.
- the **Log** tab loads newer rows every 10 seconds.
- `ui.js` closes menus, copies values, and asks before deletions in a
  dialog.

Every response has `X-Frame-Options: DENY` and
`Content-Security-Policy: frame-ancestors 'none'`. So no other page, not
even one on another port of the same host, can frame the Web UI and have a
person click in it.

Browsers keep cookies apart by host, not by port, so the session's cookie
also goes to other ports of the host. When agents run on keystile's
machine, serve the Web UI over HTTPS at a host name, as in
[Keep agents apart](/keystile/deploy/keep-agents-apart/#when-agents-run-on-the-servers-machine).

## Navigation

The side bar has two groups. Pages that the user's role does not allow are
left out.

- The vault group: a switch between vaults that keeps the tab, then
  **Services**, **Credentials**, **Access**, **Log**, **Members**,
  **Proposals** (with the number that wait), **Activity** and
  **Vault settings**.
- The general group: **All vaults**, **Agents**, **Users**, **Audit** and
  **Settings**.

The account menu at the top right has the account page, the language, the
theme and logging out.

## Language and theme

The Web UI is in English and Japanese. A page is in the language chosen in
the account menu, or under the login form, kept in a cookie. Without a
choice, it is the best match in the browser's `Accept-Language`, else
English.

The theme is light or dark, as chosen in the account menu and kept in a
cookie. Without a choice, it follows the OS.

Each language's words are a record in `lib/web/i18n.ml`, so a language that
lacks a message does not compile. Messages that come from the store, or
from the checks shared with the Web API, are shown in English.

## Screens

| Screen | Contents |
|---|---|
| Log in | The provider's button, and email and password unless turned off. |
| Link | For a link URL: the code from after `#`, which `ui.js` fills in, and a button to the provider. |
| All vaults | The vaults the user is in, with their numbers of services, credentials and agents. For an owner, the other vaults too, marked as not joined. Create a vault, or join or delete one from its ⋯ menu. |
| Join | For an owner who opens a vault they are not in: a button to join as its admin. |
| Vault | The tabs below. |
| Service form | Host, port (empty means HTTPS on 443 only), path prefix, the auth type and its fields, substitutions and where they apply, and whether it is enabled. Credential keys are chosen from the vault's keys. A new service can start from a template, which fills the form and links the provider's document. |
| Agents | Agents, their vaults and active sessions. Create, delete, create a session (the token and the environment are shown once), revoke one, and create or revoke run tokens (shown once). |
| Users | Users, their roles and their linked accounts. Create one with a role, change the role, delete, create a link URL (shown once), unlink. |
| Account | Change the password. Create API tokens (shown once) and revoke them. Link and unlink accounts. |
| Audit | The record of changes, filtered by who, what and on what. |
| Settings | Change the master password, the log's retention and the record's retention. Download the CA certificate. |

The tabs of a vault:

| Tab | Contents |
|---|---|
| Services | List, create, edit, enable, disable, delete. |
| Credentials | Keys. Set and delete. Values cannot be read. OAuth credentials are pasted or connected through the provider. |
| Access | Which agents have access. Add and remove. |
| Log | The [request log](/keystile/how-it-works/request-log/), with filters. |
| Members | Add, change the role, remove. |
| Proposals | For a user with the `member` role: the list, and a page for each proposal to approve or reject it. See [Proposals](/keystile/how-it-works/proposals/). |
| Activity | The vault's [record of changes](/keystile/how-it-works/record-of-changes/), for admins. |
| Vault settings | The policy for unmatched hosts, proposals, rename, delete. |
