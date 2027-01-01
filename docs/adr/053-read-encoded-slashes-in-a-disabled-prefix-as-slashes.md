# ADR 053: Read `%2F` as `/` too in the prefix of a disabled service

- Status: Accepted
- Date: 2027-01-01

## Context

`/@scope%2Fpkg` and `/@scope/pkg` are one path to some servers and two to others. [ADR 050](050-refuse-paths-that-change-service-when-decoded.md) says what keystile does when the path of a request has the `%2F`, not when a path prefix has it.

## Decision

With `/@scope%2F` disabled, `/@scope/pkg` gets the 400 of ADR 050, and `/@scope%2Fpkg` still gets 403. `%5C` in a prefix is read the same way. An enabled service matches only the form in which its prefix is written, so adding one for `/@scope/` allows `/@scope/pkg` again.

## Alternatives

- The same for enabled services: next to services for `/` and `/@scope%2F`, npm's `/@scope/pkg/-/pkg-1.0.0.tgz` would get 400, and `npm install` would fail.
- Tell owners to disable `/@scope/` as well: nothing reminds the one who disables a single form.
- 403 for the other forms: `/admin%2Fx` next to a disabled `/admin/` already gets 400.

## Consequences

- With `/@scope%2F` disabled, `npm ci` cannot download the packages of the scope.
- An upstream that tells the forms apart loses requests too: GitLab's subgroups of `group` are under `/api/v4/groups/group%2F`, and disabling that also stops `/api/v4/groups/group/projects`.
