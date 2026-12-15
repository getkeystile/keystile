# ADR 028: Run several servers on one PostgreSQL database

- Status: Accepted
- Date: 2026-12-11

## Context

Teams want more than one keystile server, behind a load balancer, for
availability. Most state was in the database already; the logins that wait
for the OpenID Connect provider and some limits were in each server's memory.

## Decision

Keep in the database whatever decides who may do what: the waiting logins
move there, sealed with the data key. Keep in memory what only protects or
speeds up one server: the limits on failed logins and on connections, leaf
certificates, the provider's keys; the documents say they are per server.

## Alternatives

- Sticky sessions at the load balancer: a login fails when its server goes away, and L4 balancers cannot pin a browser.
- The limits on failed logins in the database: a write on every attempt, for a limit that the number of servers multiplies by a small factor.

## Consequences

- No sticky sessions; any server finishes a login and serves any session.
- With N servers, an attacker gets N times the login attempts.
