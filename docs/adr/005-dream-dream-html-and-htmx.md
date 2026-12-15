# ADR 005: Serve the Web API and UI with Dream, dream-html and htmx

- Status: Accepted; dream-html replaced by [033](033-write-the-ui-html-with-a-module-of-its-own.md)
- Date: 2026-12-03

## Context

keystile serves a Web API and a Web UI for owners.

## Decision

Use Dream, the owner's choice, for routing, cookies, forms and the HTTP
server; write HTML with dream-html, typed HTML that escapes text by default,
with htmx attributes; serve htmx 2 from keystile itself, with no CDN and no
JavaScript build step.

## Alternatives

- Dream's `.eml` templates: need a preprocessor, and are not checked by the type system.
- TyXML: its types are stricter than needed, and slow to compile.
- htmx 4.x: dream-html's `Hx` module targets htmx 2 (decided 2026-12-04).

## Consequences

- `Dream.csrf_tag` needs Dream's own sessions, which keystile does not have, so the CSRF token is derived from the UI session.
- Dream's server does not expose the connection after `CONNECT`, so the proxy uses another library ([ADR 006](006-cohttp-lwt-in-the-proxy.md)).
