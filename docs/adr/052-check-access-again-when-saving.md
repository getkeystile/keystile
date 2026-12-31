# ADR 052: Check access again in the transaction that saves a change

- Status: Accepted
- Date: 2026-12-31

## Context

keystile checks who sends a request, and their role, when the request arrives. The change that it saves must also be allowed by the roles, members, passwords, tokens and sessions there are when it is saved, on any number of servers.

## Decision

A change is judged by the access at the time it is saved. `Store.as_actor` takes what the request showed (a token, a UI session, a password, an identity), the routes add the role they need, and `Store.transaction` checks both after it takes the write lock, before it writes. All that is checked changes only under that lock, so it holds until the commit. If the check fails, nothing is written or recorded, and the request is answered as if it had arrived without the access. A link URL is used by someone who is not logged in, so it is judged by its maker, who must still be an owner; deleting them, or taking the role away, also deletes their unused link URLs.

## Alternatives

- Check again in each handler, just before the write: the check and the write would not be one step, and every write would need a check of its own.
- A condition in each `UPDATE` and `INSERT`: dozens of statements to keep right, and none says why it changed no row.
- Lock the user's row (`SELECT ... FOR UPDATE`): SQLite has no such lock, and a second lock could deadlock with the advisory one.
- Hold the transaction from the first check: the other writes would wait until the whole request is handled.

## Consequences

- `as_actor` cannot be called without saying what to check. A role that a handler checks by itself is written twice: as `And_handler` in the route table, and with `Store.requiring` in the handler; a write without the second raises an error.
- Changes name vaults and agents by ID, so a new one with the same name is not changed.
- Connecting an OAuth credential or linking an account ends with the UI session that started it. One in progress during the upgrade is started again.
