# ADR 017: Put llms.txt at the root of the repository, not on the server

- Status: Accepted; superseded in part by [035](035-publish-the-documents-as-a-starlight-site.md), which serves `llms-full.txt` on the site
- Date: 2026-12-10

## Context

Agents that read about keystile benefit from a short index of its documents
in the form of https://llmstxt.org/. It could live in the repository, be
served by `keystile server` at `/llms.txt`, or both.

## Decision

`llms.txt` lives at the root of the repository only, and links each document
and skill as a raw Markdown file on GitHub. The documents are Markdown
already, so there are no per-page copies and no `llms-full.txt`. A test
checks that every link exists and that every document and skill is listed.

## Alternatives

- Served by the server: the binary would carry the documents, and a server open to a network would show its version to anyone.
- `llms-full.txt`: architecture.md alone is over 40 KB; an index lets the agent read what it needs.

## Consequences

- The links point at `main`, so they describe the latest code, not a release.
