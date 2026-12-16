# ADR 035: Publish the documents for users and operators as a Starlight site

- Status: Accepted
- Date: 2026-12-15

## Context

The documents for users and operators were long Markdown files in `docs/`,
read on GitHub, with no home page, search or side bar. Similar open source
tools keep their documents in the main repository and publish them as a site.

## Decision

The documents for users and operators, and how keystile works, are pages in
`site/src/content/docs/`, built with Astro and Starlight (MIT) and published
by GitHub Pages at `https://getkeystile.github.io/keystile/`. `docs/` keeps
what contributors read. The site also serves `llms.txt` and `llms-full.txt`;
the repository's `llms.txt` stays, and links the pages' Markdown.

## Alternatives

- Hugo in a repository of its own: no Node, but a theme to write, and the documents and the code would change in two repositories.
- Only a home page, with the documents left in `docs/`: no search or side bar, and the long files stay.

## Consequences

- Node and npm packages build the site (`docs/dependencies.md`); none is in the binary.
- Changes of behavior change a page of the site in the same pull request.
- The binaries of 0.1.0 link to `docs/` at their tag; later versions link to pages of the site through `Keystile.docs`. The skills' link to `docs/openapi.yaml` keeps the version's tag (`test/skills` checks it).
- Released binaries and skills keep their links, so a page keeps its URL: a page that moves leaves its old URL in `redirects` of `site/astro.config.mjs`. `test/docs/test_site.ml` checks that each link of `bin/` and `skills/` names a page and a heading.
- [017](017-llms-txt-in-the-repository.md) is superseded in part: the site serves `llms-full.txt`.
