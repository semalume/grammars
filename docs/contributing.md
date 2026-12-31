# Contributing to the Semalume grammar registry

This repository is the Semalume code-language grammar registry: Semalume
semantics sources (`.smls`), golden corpora, formatting sources and the
port/conformance tooling. PARG grammar sources are not tracked here — the
canonical sources live in `parsanol/grammars` and are pinned in
`mapping/parsanol-grammars.json`; for parser-profile languages the committed
`languages/<id>/<id>.parg` is a deterministic projection of the deep grammar
under the `.smls` bindings.

Everything flows through a branch and a pull request. Never push to `main`,
never push tags, stage files by explicit path, and never add AI-attribution
trailers (see `docs/governance.md` and SML 14).

## Contents

- [Prerequisites](#prerequisites)
- [The one-command onboarding gate](#the-one-command-onboarding-gate)
- [Adding a language](#adding-a-language)
- [Extending an existing language](#extending-an-existing-language)
- [Parser-profile languages and the projection gate](#parser-profile-languages-and-the-projection-gate)
- [Provenance and licensing](#provenance-and-licensing)
- [Bindings (`.smls`)](#bindings-smls)
- [Corpus cases and golden tokens](#corpus-cases-and-golden-tokens)
- [Receipts](#receipts)
- [Dry-run contribution fixtures](#dry-run-contribution-fixtures)
- [Migration sources](#migration-sources)
- [CI gates and the PR checklist](#ci-gates-and-the-pr-checklist)

## Prerequisites

- Ruby 3.4+ (CI uses Ruby 3.4 for the registry jobs).
- `git fetch origin` so the worktree is based on `origin/main`.
- Optional engine toolchain for building golden corpora and projection
  checks (the static gates work without it):
  - a `parsanol/grammars` checkout (`../parsanol/grammars`),
  - a `semalume-ruby` checkout (`../semalume-ruby`) and the `parsanol` gem,
  - a built `semalume-rs` release binary (`../semalume-rs/target/release/semalume-rs`).

## The one-command onboarding gate

`tools/onboard_language.rb` is the single local command for adding or
extending a language. `--check` runs the same gates as CI:

```sh
ruby tools/onboard_language.rb --language <id> --check
```

| Check | What is verified |
|---|---|
| `layout` | `manifest.json`, `<id>.smls`, `corpus/cases.json`, `corpus/corpus.json` exist; no compiled outputs in the source tree |
| `manifest-schema` | `schema/language-manifest.schema.json` |
| `manifest-contract` | id/directory match, artifact paths and source hashes, entries/default_entry, vocabulary version, capability tier, corpus path |
| `provenance-license` | upstream identity, attribution, ported_by/ported_at, deviations, license agreement and Rouge/Pygments notice obligations |
| `grammar-source` | `grammar_source` matches the pinned entry in `mapping/parsanol-grammars.json`; materialized tokenizer grammar hash when present |
| `projection` | parser profile: projection block hash chain (deep grammar, bindings, derived grammar), counts and report digest; tokenizer profile: no projection block |
| `bindings` | static `.smls` parse, vocabulary roles/modifiers, grammar/entry, embed/delegate/literate closure |
| `corpus` | corpus schema, cases.json sync, token coverage, vocabulary roles/modifiers, tag syntax |
| `capability-matrix` | derived capability claims/tiers and the committed `receipts/language-capability-matrix.json` |
| `onboarding-receipt` | `receipts/onboarding/<id>.json` is present (`--require-receipt`) and current |
| `projection-extraction` | (optional) re-runs `semalume-rs tailor` when a deep grammar and binary are available; skipped otherwise — CI's `projection-gate` job covers every parser-profile language |
| `corpus-token-replay` | (optional) replays corpus cases through compiled artifacts when `--artifacts-dir` and a binary are given; skipped otherwise |

Useful flags:

- `--root DIR` — operate on another registry root (fixtures/tests).
- `--all` — check every registered language.
- `--json` — emit the check report as JSON.
- `--require-receipt` — fail when `receipts/onboarding/<id>.json` is missing
  (required by CI for newly added languages).
- `--artifacts-dir DIR`, `--semalume-bin PATH`, `--semalume-ruby DIR`,
  `--deep-grammar FILE`, `--parsanol DIR` — enable the optional engine checks
  and `--build-corpus`.

`--write` scaffolds or refreshes a language, syncs capability claims and the
capability matrix receipt, and writes the onboarding receipt. `--dry-run`
stages the contribution in a temporary registry overlay (or `--out DIR`) and
runs the full gate there without touching `--root`.

## Adding a language

1. **Add the grammar to `parsanol/grammars`.** For a tokenizer profile the
   canonical grammar is `lite/grammars/<id>.parg`; for a parser profile it is
   the deep grammar `grammars/<unit>.parg` (see
   [Parser-profile languages](#parser-profile-languages-and-the-projection-gate)).
   Capture names come from `as <capture>` terms on rules.

2. **Pin and materialize the grammar source** (with a local
   `parsanol/grammars` checkout):

   ```sh
   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --write-mapping
   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --write-manifests
   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --materialize
   ```

   In CI the same is done from the pinned commit with
   `ruby tools/parsanol_sync.rb --fetch-pin "$RUNNER_TEMP/parsanol-grammars" --materialize --check`.

   When the grammar lives at a new pin commit, update
   `mapping/parsanol-grammars.json` and every manifest through
   `parsanol_sync.rb` as above; do not hand-edit `grammar_source`.

3. **Prepare the contribution inputs**: appearance bindings (`<id>.smls`),
   corpus seed cases (`cases.json`), provenance/licensing metadata, and
   optionally the grammar source file itself. You can pass them as flags or
   as a contribution JSON (the same format as
   `fixtures/onboarding/dry_run/contribution.json`):

   ```json
   {
     "kind": "semalume.onboarding-contribution",
     "schema_version": "1.0.0",
     "language": "mylang",
     "title": "My Lang",
     "description": "My Lang grammar for Semalume.",
     "version": "1.0.0",
     "aliases": ["mylang"],
     "filenames": ["*.mylang"],
     "mimetypes": [],
     "tags": ["language", "mylang"],
     "profile": "tokenizer",
     "entries": [{ "name": "main", "grammar_entry": "main" }],
     "default_entry": "main",
     "grammar_source": {
       "repository": "parsanol/grammars",
       "branch": "main",
       "commit": "<40-hex parsanol/grammars commit>",
       "profile": "tokenizer",
       "path": "lite/grammars/mylang.parg",
       "sha256": "sha256:<grammar sha256>"
     },
     "provenance": {
       "upstream": "pygments",
       "upstream_version": "2.20.0",
       "upstream_class": "pygments.lexers.mylang.MyLangLexer",
       "upstream_file": "pygments/lexers/mylang.py",
       "upstream_tag": "mylang",
       "upstream_checksum": "sha256:<pinned archive sha256>",
       "license": ["BSD-2-Clause"],
       "attribution": "Port based on Pygments 2.20.0 (BSD-2-Clause).",
       "pygments_notice": true,
       "ported_by": "Your Name",
       "ported_at": "2026-12-31",
       "deviations": []
     },
     "license": ["BSD-2-Clause"],
     "files": {
       "bindings": "mylang.smls",
       "cases": "cases.json",
       "corpus": "corpus.json",
       "grammar": "mylang.parg"
     }
   }
   ```

   `files.corpus` may be omitted when you build the golden corpus with the
   reference engine (next step).

4. **Build the golden corpus** from `cases.json` (requires compiled artifacts
   and the `semalume-rs` binary; `--build-corpus` compiles the language
   closure with `--semalume-ruby` and tokenizes with `--semalume-bin`):

   ```sh
   ruby tools/onboard_language.rb --language mylang \
     --from template --input path/to/contribution \
     --root . --write --build-corpus \
     --semalume-ruby ../semalume-ruby \
     --semalume-bin ../semalume-rs/target/release/semalume-rs
   ```

   Without the engine toolchain, build the corpus with
   `tools/build_corpus.rb` (see the README "Validation and conformance
   tools") and pass `--corpus FILE` to `--write`.

5. **Dry-run first (optional but recommended)**:

   ```sh
   ruby tools/onboard_language.rb --language mylang \
     --from template --input path/to/contribution \
     --root . --dry-run --out /tmp/mylang-staged
   ```

6. **Write the contribution** into the registry: this writes the language
   directory, adds the mapping entry (when absent and derivable), syncs
   capability claims and `receipts/language-capability-matrix.json`, and
   writes `receipts/onboarding/mylang.json`:

   ```sh
   ruby tools/onboard_language.rb --language mylang \
     --from template --input path/to/contribution --root . --write
   ```

7. **Verify** with the single gate command, then commit the explicit files
   and open a pull request:

   ```sh
   ruby tools/onboard_language.rb --language mylang --check --require-receipt
   ```

   New languages must include `receipts/onboarding/<id>.json`; CI enforces it
   for newly added language directories.

## Extending an existing language

Edit the source files directly, then refresh the derived artifacts and
receipts:

- **Bindings (`.smls`)**: edit `languages/<id>/<id>.smls`; run
  `ruby tools/onboard_language.rb --language <id> --write` (refreshes the
  manifest semantics source hash, capability claims/receipt and the onboarding
  receipt). For parser-profile languages, also re-run the tailor gate so the
  projection block stays in sync.
- **Corpus cases**: edit `languages/<id>/corpus/cases.json`, rebuild
  `corpus/corpus.json` with `--build-corpus` (or `tools/build_corpus.rb`),
  then run `--write` and `--check`.
- **Semantic-lint profile**: add `languages/<id>/<id>.smll` and
  `languages/<id>/corpus/semantic-cases.json`, run
  `ruby tools/semantic_lint_conformance.rb --all --bin ... --build-dir ...
  --receipt receipts/semantic-lint-conformance.json`, then
  `ruby tools/capability_matrix.rb --write-manifests --write` and
  `ruby tools/onboard_language.rb --language <id> --write`.
- **Formatting model**: add `formatting/<id>.smlf` and
  `formatting/corpus/<id>.json`; refresh `receipts/format-conformance.json`
  with `ruby tools/format_conformance.rb` (see the formatting workflow),
  then sync the capability matrix and onboarding receipt.
- **Manifest metadata** (provenance, aliases, filenames, MIME types): edit
  `manifest.json`; `--write` validates and syncs the derived capability
  claims.

Always finish with `ruby tools/onboard_language.rb --language <id> --check`
and the relevant CI jobs.

## Parser-profile languages and the projection gate

Parser-profile languages have a canonical deep grammar in
`parsanol/grammars/grammars/<unit>.parg` and a committed derived tokenizer
grammar `languages/<id>/<id>.parg`, produced deterministically by
`semalume-rs tailor` from the deep grammar and the `.smls` appearance
bindings:

```sh
semalume-rs tailor --language <id> \
  --deep-grammar ../parsanol/grammars/grammars/<unit>.parg \
  --smls languages/<id>/<id>.smls \
  --out-dir /tmp/extracted/<id>

ruby tools/tailor_lite_grammar.rb --language <id> \
  --deep-grammar ../parsanol/grammars/grammars/<unit>.parg \
  --semalume-bin ../semalume-rs/target/release/semalume-rs \
  --artifacts-dir ../build/artifacts --write
```

`tools/tailor_lite_grammar.rb --check` (CI job `projection-gate`) verifies
that the committed derived grammar matches a fresh extraction, that every
`rule`/`path`/`embed` selector resolves against the deep grammar, that the
manifest `projection` block matches the fresh report digest, and (with
artifacts) that corpus token streams equal `tokens(lite) ==
project(parse(deep))`.

The onboarding tool records the static projection hash chain
(`projection` check) and, when `--deep-grammar`/`--parsanol` and
`--semalume-bin` are available, re-runs the extraction check. A parser-profile
contribution may supply the `projection` block in its contribution JSON (see
`fixtures/onboarding/dry_run_parser/`) or let `--write` derive it with
`--deep-grammar` and `--semalume-bin`.

The next deep grammars to tailor are scheduled in
`mapping/tailoring-wave.json` (`tools/tailoring_wave.rb`); missing deep
grammars are requested with the "Missing deep grammar" issue template.

## Provenance and licensing

Every language manifest carries a `provenance` object. The onboarding gate
requires:

- `upstream`, `upstream_version`, `upstream_class`, `license` (schema
  required);
- `attribution` naming the upstream (and the upstream version for Rouge and
  Pygments material);
- `ported_by` (a real contributor name — never a fabricated identity) and
  `ported_at` (`YYYY-MM-DD`);
- `deviations` (array of documented deviations from the upstream reference);
- `pygments_notice` (boolean);
- `license` on the manifest matching `provenance.license`.

License obligations:

- **Rouge** (`upstream` contains `rouge`): the manifest license must include
  `MIT`; `pygments_notice` must be `true` (Rouge adapted Pygments material
  under BSD-2-Clause — carry `["MIT", "BSD-2-Clause"]` when Pygments-derived
  material is included); attribution must name the upstream version.
- **Pygments** (`upstream` contains `pygments`): license must include
  `BSD-2-Clause`; `pygments_notice` must be `true`; attribution must name the
  upstream version.
- **Other upstreams**: record the upstream license and attribution; set
  `pygments_notice` to `true` only when Pygments material is included.

Never remove or weaken an upstream notice. Record rendered-style differences
for Rouge ports in `languages/<id>/intentional-differences.json`; semantic
differences belong in `provenance.deviations`.

## Bindings (`.smls`)

A bindings source maps grammar captures to canonical vocabulary roles:

```
semalume_semantics "1.0" language mylang {
  grammar "mylang.parg" entry "main"

  rule keyword_token -> scope keyword.control
  path body.identifier -> scope entity.name.variable
  rule comment_line_token -> scope comment.line modifier documentation

  embed inline_code with grammar "../inner/inner.parg" entry "main"
}
```

- Header: `semalume_semantics "1.0" language <id> {`; the language must match
  the directory id; `grammar "<id>.parg" entry "<entry>"` must match the
  manifest artifact path and an entry `grammar_entry`.
- Bindings: `rule <capture> -> scope <role>` or `path <a.b.c> -> scope <role>`,
  with optional `modifier <name>[,<name>...]` clauses.
- Roles and modifiers come from `vocabulary/semalume-vocabulary.json`;
  unknown roles/modifiers fail the onboarding gate.
- `embed <capture> with grammar "../<sibling>/<sibling>.parg" entry "<entry>"`
  (optional `max_depth N`), `delegate root "..." entry "..." language "..."
  entry "..." [needle "<role>"]`, and `literate base "..." entry "..." tex
  "..." entry "..." [style auto|bird|latex]` reference sibling languages
  whose `.smls` must exist (fail-closed closure).

## Corpus cases and golden tokens

- `corpus/cases.json` is the seed: an array of
  `{"name", "input", "tags"}` objects (optional `entry`). Names are unique;
  tags are lowercase kebab-case. Canonical tags: `valid`, `edge`, `recovery`,
  `utf8`, `crlf`, `embedded`, `unicode`, `empty`, `error` (plus
  language-specific tags such as `comments`, `template`, `mixed`).
- Include at least one `valid` case and at least one `recovery` (malformed)
  case; include `crlf`/`utf8`/`unicode` cases where the language can express
  them, and an `embedded`-tagged case for languages with
  embed/delegate/literate declarations.
- `corpus/corpus.json` is the golden token stream produced by the reference
  engine (`tools/build_corpus.rb` or `onboard_language.rb --build-corpus`).
  Never hand-edit golden tokens: change the grammar/bindings or the seed
  cases and rebuild. The corpus pins the compiled package checksums
  (`artifacts.grammar_checksum`, `artifacts.semantics_checksum`).
- `cases.json` must stay in sync with `corpus.json` (same names, inputs and
  entries); tokens must be contiguous, cover every input byte, and use
  vocabulary roles and modifiers.

## Receipts

Receipts are deterministic, machine-readable records re-derived by tools and
re-checked in CI; never hand-edit them.

| Receipt | Generated by | Gate |
|---|---|---|
| `receipts/onboarding/<id>.json` | `onboard_language.rb --write` | `onboard_language.rb --check` (required for new languages) |
| `receipts/language-capability-matrix.json` | `capability_matrix.rb --write` (also done by `onboard_language.rb --write`) | `capability_matrix.rb --check` |
| `receipts/semantic-lint-conformance.json` | `semantic_lint_conformance.rb --all --receipt ...` | `semantic_lint_conformance.rb --check` |
| `receipts/format-conformance.json`, `format-*.json` | formatting tools | formatting workflow |
| `receipts/tailoring-wave-verification.json`, `mapping/tailoring-wave.json` | `tailoring_wave*.rb` | `tailoring_wave.rb --check` / verification receipt |
| `receipts/token-stream-parity.json`, `receipts/token-stream-digest-parity.json` | `token_stream_parity.rb`, `token_stream_digest_parity.rb` | `--check` in CI |
| `badges/index.json`, `badges/summary.json`, `badges/languages/*.json` | `conformance_badges.rb --write` | `conformance_badges.rb --check` |

The onboarding receipt records the language's source digests, provenance
summary, derived tier/capabilities and static check list with a canonical
`checksum`; engine-dependent checks are intentionally excluded so the receipt
is reproducible without the engine.

## Dry-run contribution fixtures

Two fixtures exercise the documented flow end-to-end in
`tools/test_onboard_language.rb`:

- `fixtures/onboarding/dry_run/` — a tokenizer-profile contribution
  (`MiniExpr` ANTLR4 lexer translated to PARG, bindings, cases and golden
  corpus), including a recovery diagnostic case and a documented unmapped
  token.
- `fixtures/onboarding/dry_run_parser/` — a parser-profile contribution
  demonstrating the static projection provenance chain.

Run the self-test (including a synthetic registry, negative drift cases,
migration scaffolds and the dry-run fixtures):

```sh
ruby tools/test_onboard_language.rb
```

To stage a fixture into an overlay registry without touching your checkout:

```sh
ruby tools/onboard_language.rb --language demo --from fixture \
  --input fixtures/onboarding/dry_run --root <registry-root> \
  --dry-run --out /tmp/staged-registry
```

## Migration sources

`--from` supports:

| Source | `--input` | Effect |
|---|---|---|
| `template` | contribution JSON or none | metadata from JSON/flags, files from `--smls`/`--cases`/`--corpus`/`--grammar` |
| `fixture` | contribution directory | contribution JSON + conventional files |
| `antlr` | `.g4` lexer grammar | PARG + SMLS scaffold via `tools/ecosystem/antlr_lexer.rb` |
| `textmate` | scope list | role map via `tools/ecosystem/textmate_scopes.rb` + bindings scaffold from `--grammar` captures |
| `treesitter` | `highlights.scm` | role map via `tools/ecosystem/treesitter_highlights.rb` + bindings scaffold |
| `prism` | Prism token list | role map via `tools/ecosystem/prism_lezer.rb` + bindings scaffold |
| `lezer` | Lezer tag list | role map via `tools/ecosystem/prism_lezer.rb` + bindings scaffold |
| `pygments` | lexer metadata JSON | manifest provenance/license defaults (`BSD-2-Clause`, `pygments_notice: true`) + bindings scaffold |
| `rouge` | lexer metadata JSON | manifest provenance/license defaults (`MIT` + `BSD-2-Clause`, `pygments_notice: true`) + bindings scaffold |

See `docs/migration/` for ecosystem-specific guides and the role mapping
tables under `mapping/ecosystem/`.

## CI gates and the PR checklist

CI (`.github/workflows/ci.yml`) runs the registry gates on every pull
request: manifest schema validation, corpus validation, capability matrix
self-test and receipt gate, tailoring wave check, parser projection gate,
semantic-lint and protocol conformance suites, formatting gates, schema/tool
syntax checks, data-distribution and contract tests, the onboarding self-test
(including the dry-run contribution fixtures), the conformance-badges gate,
and the onboarding gate for changed language directories (requiring an
onboarding receipt for newly added languages).

Before opening a pull request:

- [ ] `ruby tools/onboard_language.rb --language <id> --check --require-receipt`
      passes for new languages (`--check` for updates).
- [ ] `ruby tools/test_onboard_language.rb` and
      `ruby tools/test_conformance_badges.rb` pass if you touched tooling or
      the fixtures.
- [ ] `ruby tools/validate_corpora.rb` and
      `ruby tools/capability_matrix.rb --check` pass.
- [ ] `ruby tools/validate_manifests.rb languages/<id>/manifest.json` passes.
- [ ] Parser-profile languages pass `tools/tailor_lite_grammar.rb --check`.
- [ ] Provenance and licensing are complete and truthful; deviations are
      documented; no notice was removed.
- [ ] Receipts are regenerated (never hand-edited).
- [ ] Only the intended files are staged (`git diff --cached --name-only`);
      no `.claude/` state, scratch notes, or local paths.
- [ ] The pull request description explains the change and links the issue;
      commits carry the real author and no AI-attribution trailer.

See `docs/reviewing.md` for the reviewer checklist and
`docs/governance.md` for the governance and versioning process.
