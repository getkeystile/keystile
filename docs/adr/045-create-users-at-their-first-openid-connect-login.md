# ADR 045: Create users at their first OpenID Connect login, when the ID token has a claim

- Status: Accepted
- Date: 2026-12-17

## Context

[ADR 001](001-scope-of-the-first-version.md) left out sign-up, and [ADR 013](013-log-in-with-openid-connect.md) never creates users, because an owner created every user. A team whose provider already decides who may log in must still have an owner create each member and send a link URL, a secret that travels through chat or email.

## Decision

With `--oidc-create-users` and `--oidc-create-users-claim NAME=VALUE`, a login whose identity (issuer and subject) is linked to no user creates a user with the instance role `no-access`, never more, and links the identity, in one write transaction; the unique (issuer, subject) of `user_identities` keeps it one user under logins at once on several servers. Only an ID token whose top-level claim `NAME` is the string `VALUE`, or an array with it, creates one: compared byte for byte, with case; a missing, `null`, number, object, empty or nested claim does not match. `VALUE` is UTF-8 without control characters, spaces allowed, for group names such as `開発チーム`. The user's email is the ID token's `email`: ASCII of the dot-atom form, at most 254 bytes, not `email_verified: false`; and never another user's, which is refused, not matched. The flag alone refuses to start: every account the provider lets in would get a user. The record of changes has `user.create` (with `via: oidc`) and `identity.link`, by the new user.

## Alternatives

- Warning instead of refusing without a claim: a provider such as Google lets anyone log in.
- A role from a claim: the provider would decide roles; vault admins add members, as now.
- Matching existing users by email: some providers let users change their email.
- Requiring `email_verified: true`: providers such as Entra ID do not send it; an ID token without it creates a user, and only `false` is refused. Where users can change their email, an owner checks the linked identity before adding a created user to a vault.
- Nested claims (`realm_access.roles`): one top-level name is simpler to check; providers can map groups to one.

## Consequences

- Created users have a password nobody knows: they log in, and confirm actions ([ADR 044](044-confirm-sensitive-actions-each-time.md)), at the provider.
- A member who leaves the group keeps their user until an owner deletes it; the claim is checked only when a user is created. A user deleted while still in the group is created again at the next login.
- An ID token without a usable email creates no user; an owner adds that member as before.
