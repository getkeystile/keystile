# ADR 033: Write the Web UI's HTML with a module of keystile's own

- Status: Accepted
- Date: 2026-12-15

## Context

dream-html, which [ADR 005](005-dream-dream-html-and-htmx.md) chose, and
pure-html, which it depends on, are GPL-3.0-or-later, so the static binaries
and images that link them would have to be distributed under the GPL, not MIT.

## Decision

Write the HTML with `lib/web/html.ml`, a module of about 230 lines with only
the elements and attributes that the UI uses, called as dream-html was.

## Alternatives

- TyXML (LGPL with the OCaml linking exception): its types are stricter than needed, and slow to compile, as ADR 005 found.
- Dream's `.eml` templates: need a preprocessor, and are not checked by the type system.

## Consequences

- keystile escapes HTML itself: text, attribute values (both quotes), and URLs, which are percent-encoded with `uri` as before; tests in `test/web/test_html.ml`.
- A new element or attribute is added to `html.ml` and `html.mli` first.
