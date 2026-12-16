<!-- Thank you for contributing to keystile! -->

## Description
<!-- Briefly describe your changes. -->

## Related Issue and Motivation
<!-- Why is this change required? If it closes an issue, link to it here. -->

Fixes #NNN

## Checklist

- [ ] Tests added, if applicable.
- [ ] `nix build` (all the tests and the format check) passes, and `dune fmt` leaves no changes.
- [ ] `go vet ./...`, `go test ./...` and `gofmt -l .` run in `terraform-provider-keystile/`, if the provider changed.
- [ ] `docs/openapi.yaml` updated, if the Web API changed.
- [ ] For any user-facing changes: the page in `site/src/content/docs/` updated (and `README.md` when the highlights, installation or first steps change), and the UI's `en` and `ja` text.
