# Semalume grammar registry documentation

- [Contributing](contributing.md) — add or extend a language with the
  one-command onboarding flow (`tools/onboard_language.rb`), provenance and
  licensing, corpus rules, receipts and the PR checklist.
- [Reviewing](reviewing.md) — reviewer responsibilities, reproducibility
  commands, checklists by change type and red flags.
- [Governance and versioning](governance.md) — open governance, versioning of
  SML specifications and the vocabulary, capability tiers/matrix and the
  public conformance-badge artifact, releases and deprecation.
- [Migration guides](migration/README.md) — migrating grammar sources from
  [Pygments](migration/pygments.md), [Rouge](migration/rouge.md),
  [TextMate](migration/textmate.md) and
  [tree-sitter](migration/treesitter.md).

Other repository documentation:

- `README.md` — registry layout, canonical grammar sources, compiled packages,
  validation and conformance tools, data distribution.
- `formatting/README.md` — formatting model catalog and unsupported
  constructs.
- `fixtures/onboarding/README.md` — the dry-run contribution fixtures tested
  by `tools/test_onboard_language.rb`.
