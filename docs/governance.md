# Open governance and versioning

This document describes how the Semalume grammar registry makes decisions,
who decides, and how specifications, the vocabulary, artifacts, capability
data and releases are versioned. It is the operational process for this
repository; the normative rules for provenance, licensing, immutability and
release are in the SML 14 specification in
[`semalume/docs`](https://github.com/semalume/docs) (canonical rendered site:
<https://semalume.github.io/docs/>).

## Principles

1. **Open contribution and review.** Every change — a new language, a
   vocabulary role, a tool, a receipt — is proposed in a public issue or
   pull request and reviewed in public. No direct pushes to `main`, no tags.
2. **Evidence over declaration.** Capabilities, tiers and conformance claims
   are derived from committed sources, manifests and conformance receipts by
   tools (`tools/capability_matrix.rb`, `tools/conformance_badges.rb`), never
   declared by hand. A claim without reproducible evidence is rejected.
3. **Single source of truth.** PARG grammars live in `parsanol/grammars`
   (pinned here); specifications live in `semalume/docs`; the vocabulary lives
   in `vocabulary/semalume-vocabulary.json`; themes live in `semalume/themes`;
   the four runtimes are independent consumers. Derived artifacts, receipts
   and badge data are generated, never hand-edited.
4. **Compatibility by default.** Established symbols, roles, schemas and
   published artifacts are not silently removed or renamed. Breaking changes
   are explicit version decisions with migration notes.
5. **Real identities and reversible actions.** Commits and pull requests
   carry the real author identity; fabricated bot identities and AI-attribution
   trailers are prohibited. Destructive or outward-facing actions are
   reversible or explicitly approved by the owner.

## Roles and decision-making

- **Owner / maintainer (semalume organisation).** Sets direction, approves
  releases, chooses release versions, and has final say on
  backward-incompatible changes, vocabulary major versions, specification
  editions and licensing questions.
- **Maintainers / reviewers.** Review pull requests, reproduce gates, verify
  provenance and evidence, and merge approved changes. Reviewers are listed
  by the owner; contributions from any reviewed maintainer are merged through
  the same pull-request gates.
- **Contributors.** Anyone may open issues and pull requests following
  `docs/contributing.md`; a contributor's work is merged after review and
  green CI.
- **Consensus and escalation.** Proposals are discussed in issues/PRs.
  Maintainers seek consensus; if consensus is not reached, the owner decides
  and records the rationale on the issue. Any reviewer may request changes.

## Proposal and review workflow

Every change follows the same path:

1. **Proposal** — open an issue (the "Syntax request" and "Missing deep
   grammar" templates cover language/grammar requests; vocabulary and
   specification proposals use a written issue with rationale, examples and
   downstream impact).
2. **Branch and pull request** — implement the change on a branch from
   `origin/main`, stage files explicitly, and open a pull request with a
   description that states the change, evidence (commands and receipts) and
   linked issue.
3. **Automated gates** — CI runs the registry gates, the onboarding gate for
   changed languages, the parser projection gate, semantic-lint and protocol
   conformance, formatting gates, schema/tool checks, the onboarding self-test
   with dry-run contribution fixtures, and the conformance-badges gate.
4. **Review** — reviewers follow `docs/reviewing.md`; provenance/licensing,
   semantic correctness and evidence are verified, not only CI status.
5. **Merge** — maintainers merge the reviewed pull request. Merging triggers
   the canonical data build (`registry.yml` → `data-build.yml`), which builds
   and attests the `semalume-data` artifact consumed by the runtimes and the
   website snapshot.
6. **Release** — versions are chosen and released by the owner through the
   release workflow (see [Releases](#releases)), never by editing version
   files or tags by hand.

## SML specifications (SML 1–14)

The SML 1–14 series in [`semalume/docs`](https://github.com/semalume/docs) is
the canonical specification:

- SML 1 architecture and terminology; SML 2 semantics language (`.smls`);
  SML 3 themes (`.slt`); SML 4 formatting (`.smlf`); SML 5 vocabulary, roles
  and modifiers; SML 6 semantic streams; SML 7 syntax streams/lossless CST and
  diagnostics; SML 8 presentation; SML 9 packages, manifests and data
  distribution; SML 10 protocols (LSP and SMP); SML 11 embedded languages;
  SML 12 Metanorma profile; SML 13 conformance, corpora and benchmarking;
  SML 14 provenance, licensing and release policy.
- **Edition and revision.** The series is at edition 1. Every document carries
  its own revision date (`:revdate:`). A new edition is required for a
  normative change that breaks earlier conformance claims; additive
  clarifications are revisions within the edition.
- **Change process.** Specification changes are proposed and reviewed in
  `semalume/docs` first (issues/PRs, `scripts/check_docs_drift.rb` gates).
  Implementation repositories then conform to the published edition. This
  repository links to the canonical documents and does not duplicate or
  restate them.
- **Cross-repository alignment.** When a specification change affects the
  repository schemas, vocabulary or tools, the corresponding pull requests
  land together with references to the specification change; runtime
  conformance fixtures are updated in the same or linked releases.

## Vocabulary and semantic roles

The vocabulary (`vocabulary/semalume-vocabulary.json`,
`semalume.vocabulary` schema version 1.0.0) is the shared contract of roles
and modifiers for bindings, themes, corpus tokens and runtimes. Its rules are
specified in SML 5.

- **Versioning.** `vocabulary_version` is matched exactly at load time.
  Additive roles/modifiers increment the minor version; removals, renames or
  parent-chain changes increment the major version. Language manifests,
  compiled semantics packages and corpora record the vocabulary version they
  were validated against.
- **Adding or changing a role/modifier.** Open an issue describing:
  the semantic need and use cases, the role name (dotted hierarchy), parent
  role, LSP type mapping (or none), description, example bindings, and the
  affected languages/themes/mappings. Reviewers check the role is
  presentation-neutral and not duplicating an existing role. The pull request
  updates the vocabulary, ecosystem mapping tables (`mapping/ecosystem/`),
  language manifests' `vocabulary_version` where required, conformance
  fixtures/corpora and tests. Additive changes are preferred; removing,
  renaming or re-parenting established roles requires owner approval and a
  major version with migration notes.
- **Deprecation.** Deprecated roles remain resolvable for existing documents;
  they are documented as deprecated, later removed only in a major version
  explicitly approved by the owner.
- **Compatibility pinning.** Compatibility spellings and roles are pinned by
  conformance tests/corpora so an accidental removal fails CI.

## Schemas, artifacts and receipts

- **Schema versions.** Document/artifact schemas (`schema/*.schema.json`,
  `schema_version: "1.0.0"`) are compatible within a major version; higher
  minors are additive. A breaking schema change requires a major version
  change and matching validator support (SML 9, SML 14).
- **Language versions.** `manifest.version` follows
  `MAJOR.MINOR.PATCH`; breaking changes to a language's tokens/roles bump the
  major component.
- **Artifact checksums.** Compiled packages are content-addressed
  (`sha256:` checksum) and immutable; any change produces a new checksum and
  a refreshed corpus pin.
- **Receipts.** Every receipt (`receipts/*.json`, onboarding receipts, badges
  artifact) is deterministic and re-derived by its tool in CI (`--check`).
  Receipt changes are reviewed as generated evidence; hand edits are rejected.

## Capability tiers, matrix and badges

Capabilities are **derived** by `tools/capability_matrix.rb` from committed
sources, manifests and conformance receipts:

- `highlighting` — corpus and compiled semantics source present.
- `parser` — deep parser profile (`grammar_source.profile: "parser"`) with a
  verified `projection` block.
- `semantic_overlay` — declarative scope/definition/reference overlay
  (currently deferred for every language; navigation runs generic behavior).
- `semantic_lint` — `<id>.smll` profile + semantic-case fixtures + static
  validation + passing semantic-lint conformance receipt.
- `diagnostics`, `navigation`, `recovery`, `embedded_languages`, `formatting`
  — derived from sources/receipts as documented in the README.

Derived tiers: `tokenizer` (none of the deep parser/semantic-lint profiles),
`parser` (deep parser profile only), `lint` (semantic-lint profile without a
deep parser profile), `semantic` (deep parser profile plus a validated
semantic-lint profile). The tier definitions are part of the published
capability-matrix schema; changing a definition is a governance decision that
requires a schema version change, a migration note and refreshed receipts.
The priority set (`mapping/priority-languages.json`) is a curated,
unranked top-50 target set for reporting coverage; membership changes follow
the same PR review as other registry data.

### Public capability matrix and conformance badges

The public machine-readable artifacts are committed in this repository and
regenerated by tools:

| Artifact | Path | URL (raw) |
|---|---|---|
| Capability matrix receipt | `receipts/language-capability-matrix.json` | `https://raw.githubusercontent.com/semalume/grammars/main/receipts/language-capability-matrix.json` |
| Conformance-badge artifact | `badges/index.json` | `https://raw.githubusercontent.com/semalume/grammars/main/badges/index.json` |
| Registry summary badge | `badges/summary.json` | `https://raw.githubusercontent.com/semalume/grammars/main/badges/summary.json` |
| Per-language badge endpoint | `badges/languages/<id>.json` | `https://raw.githubusercontent.com/semalume/grammars/main/badges/languages/<id>.json` |

- **Badges** use the shields.io endpoint schema. Embed a language badge with
  `https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/semalume/grammars/main/badges/languages/<id>.json`
  and the registry summary with the `badges/summary.json` URL. Badge messages
  are the derived tier; colors map `tokenizer` → blue, `parser` → green,
  `lint` → yellow, `semantic` → brightgreen.
- **The conformance-badge artifact** (`badges/index.json`,
  `semalume.conformance-badges`, schema
  `schema/conformance-badges.schema.json`) is the verifiable badge/matrix
  data: per-language tier, profile, capabilities, conformance evidence
  pointers, shields payload, badge endpoint path, an `entry_digest` binding
  the badge to its capability facts, the source receipt digests
  (`capability_matrix_receipt`, `semantic_lint_receipt`,
  `format_conformance_receipt`), registry counts and a canonical `checksum`.
- **Verification.** Consumers verify an artifact with:

  ```sh
  ruby tools/conformance_badges.rb --verify badges/index.json
  ```

  The verifier validates the schema, recomputes the canonical checksum and
  every `entry_digest`, re-checks counts and the summary badge, checks the
  badge endpoint payloads when present, and (with `--root DIR` or the
  repository checkout) checks the source receipt digests and a fresh
  capability-matrix derivation. Receipt integrity and build provenance are
  additionally attested by the canonical data build/release workflows
  (`SHA256SUMS` + GitHub artifact attestation, SML 14).
- **Versioning and publication.** The artifact `schema_version` is `1.0.0`;
  additive fields bump the minor version. The artifacts are regenerated by
  `capability_matrix.rb --write` and `conformance_badges.rb --write` after
  reviewed changes and gated by `--check` in CI. The website
  (`semalume/semalume.github.io`) links the published matrix/badges data from
  semalume.org using the stable raw URLs above. Published badge files are never
  deleted silently; removing an artifact or language entry follows the
  deprecation policy below.

## Releases

Release rules are normative in SML 14 and apply to every Semalume repository:

- A release is produced through the repository's release workflow from a
  version **explicitly chosen by the owner**; contributors and automation
  never pick, bump, tag or publish versions on their own.
- Release gates include all language/theme validation, four-runtime corpus
  replay, parity with documented intentional differences only, reproducible
  rebuild matching committed checksums, complete provenance/notices, downstream
  consumer integration tests against the published dependency set, and
  positive content assertions (silent empty output fails the gate).
- Published artifacts and checksums are immutable; version files and
  checksums are never hand-edited to publish a release. A failed gate is
  fixed in source and rebuilt.
- The canonical data build (`registry.yml` → `data-build.yml`) produces the
  checksummed, attested `semalume-data` artifact on every merge to `main`; the
  site snapshot and the Ruby gem consume that artifact.

## Deprecation and retirement

- Retired forms are rejected with an explicit diagnostic naming the
  replacement, and remain traceable in documentation while the compiler
  refuses them (SML 14).
- Ledger statuses (`pending`, `in-progress`, `partial`, `ported`,
  `blocked-syntax`, `blocked-license`, `deprecated`) are evidence-backed:
  `ported` only after validation, replay and parity review; blockers only with
  owner escalation naming the blocking construct or license question.
- Removing an established language, symbol, role, schema field, receipt or
  badge endpoint requires owner approval, a deprecation note and a migration
  path; removals are never silent cleanup.

## Changes to this document

Changes to `docs/governance.md` follow the normal pull-request process with
maintainer review and owner approval for anything affecting versioning,
compatibility or the specification relationship.
