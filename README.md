# grammars
Semalume code-language grammar registry: Semalume semantics sources, golden corpora,
formatting sources, and port/conformance tooling. PARG grammars are not tracked here — the
canonical sources live in `parsanol/grammars` and are materialized at build time from a
pinned commit (see "Canonical grammar sources"). The single exception is the tailored lite
grammars: for languages whose manifest declares `grammar_source.profile: "parser"`, the
committed `languages/<id>/<id>.parg` is a deterministic projection of the deep grammar under
the `.smls` appearance bindings (see "Extracting the lite tokenizer grammar from a deep
grammar"); do not hand-edit it — change the deep grammar or the bindings and re-run
`semalume-rs tailor`. Source trees hold DSL sources only;
compiled packages are build outputs under `../build/artifacts/`.

## Layout

- `languages/<id>/` — one directory per ported language:
  - `<id>.parg` — PARG grammar DSL source. Two cases:
    - `tokenizer` profile (default): materialized at build time from the pinned
      `parsanol/grammars` commit (gitignored; do not edit — edit the canonical grammar in
      `parsanol/grammars` and re-pin; see "Canonical grammar sources").
    - `parser` profile (tailored): committed derived source — the deterministic projection of
      the deep grammar under the `.smls` appearance bindings, gated by
      `tools/tailor_lite_grammar.rb` (do not hand-edit — edit the deep grammar or the
      bindings and re-run `semalume-rs tailor`; see "Extracting the lite tokenizer grammar
      from a deep grammar").
  - `<id>.smls` — semantics DSL source
    (`semalume_semantics "1.0" language <id> { grammar "<id>.parg" entry "main" ... }`; embeds use
    `embed <capture> with grammar "../<nested>/<nested>.parg" entry "main"`)
  - `<id>.smll` — declarative semantic-lint DSL source
    (`semalume_semantic_lint "1.0" language <id> { ... }`, optional). Rules select CST leaves by
    capture/path selectors and evaluate generic analysis kinds (`duplicate-declaration`,
    `unresolved-reference`, `cycle`, `label-pattern`, `duplicate-label`, `extended-type`,
    `relation-reference`); a `catalogue` block documents implemented and planned rule codes.
  - `manifest.json` — identity, aliases, filenames, MIME types, service model, provenance
    (Rouge MIT + Pygments BSD-2-Clause notice), DSL source references + source hashes,
    `grammar_source` pin (parsanol/grammars repository, branch, commit, path, sha256),
    corpus reference
  - `corpus/cases.json` + `corpus/corpus.json` — byte-covering golden token streams with the
    compiled package checksum pins (`grammar_checksum`, `semantics_checksum`)
  - `corpus/semantic-cases.json` — semantic-lint fixture documents with expected rule codes
    (when a `.smll` profile exists)
  - `intentional-differences.json` — documented semantic deviations vs Rouge (when any)
- `vocabulary/semalume-vocabulary.json` — canonical semantic roles + modifiers.
- `schema/` — manifest, semantics package, semantic-lint package, corpus, formatting
  schemas, the language capability matrix (`capability-matrix.schema.json`,
  `semalume.capability-matrix`), priority set (`priority-languages.schema.json`,
  `semalume.priority-languages`) and semantic-depth blockers
  (`semantic-depth-blockers.schema.json`, `semalume.semantic-depth-blockers`), plus the
  data distribution schemas:
  `bundle.schema.json` (`semalume.bundle`),
  `collection.schema.json` (`semalume.collection`), `lockfile.schema.json` (`semalume.lock`),
  `registry.schema.json` (`semalume.registry`), `register.schema.json` (`semalume.register`)
  and `cache-index.schema.json` (`semalume.cache-index`).
- `models/contracts.json` — canonical field contract definitions (with JSON Schema
  field specs) for shared runtime payloads (format result/edit fields, engine-error
  payload/codes); `tools/contracts_sync.rb --write` generates
  `schema/format-result.schema.json` and `schema/engine-error.schema.json` and refreshes
  `conformance/{format-result,engine-errors}.json`, while `--check` gates schema and
  fixture-profile drift against the model in CI. The Rust/Python/TypeScript/Ruby runtime
  tests exercise the same fixtures.
- `mapping/priority-languages.json` — curated top-language set (50 registry ids grouped by
  ecosystem role) used by the capability matrix to report semantic-depth coverage; every
  member targets the `semantic` tier.
- `mapping/semantic-depth-blockers.json` — per-language blockers for deferred priority
  capabilities (catalogue of blocker codes with capability, owner and detail, plus
  per-language notes). The capability matrix validates that every deferred priority
  capability names a matching blocker and that blockers disappear once a capability becomes
  available; the receipt publishes the catalogue, defaults, per-language `blockers` and
  `counts.priority.blockers_by_code`.
- `mapping/ecosystem/` — external token-taxonomy mappings (`textmate-scopes.tsv`,
  `prism-tokens.tsv`, `lezer-tags.tsv`, `treesitter-captures.tsv`,
  `antlr-token-roles.tsv`) onto canonical Semalume semantic roles.
- `fixtures/ecosystem/` — importer fixtures (`textmate/scopes.txt`, `prism/tokens.txt`,
  `lezer/tags.txt`, `treesitter/highlights.scm`, `antlr/SampleLexer.g4`).
- `fixtures/onboarding/` — dry-run contribution fixtures (`dry_run` tokenizer-profile
  contribution, `dry_run_parser` parser-profile projection fixture) exercised by
  `tools/test_onboard_language.rb`; see `fixtures/onboarding/README.md`.
- `docs/` — contributor guide (`contributing.md`), reviewer guide (`reviewing.md`),
  open governance and versioning process for SML specs and the vocabulary
  (`governance.md`), and migration guides from Pygments, Rouge, TextMate and
  tree-sitter grammars (`migration/`).
- `formatting/<id>.smlf` — formatting DSL sources (`semalume_formatting "<id>" { ... }`)
  for 33 languages; see `formatting/README.md` for the model catalog, options and
  documented unsupported constructs. `json.smlf` uses the token/pair constructs;
  `markdown.smlf` and `adoc.smlf` use the SML4 block constructs (`block heading`,
  `block fence`, `block list`, `block table`, `block callout`) for block-document
  formatting. The brace-language models `javascript`, `typescript`, `css`, `java`, `c`,
  `cpp`, `go`, `rust`, `php`, `csharp`, `dart`, `protobuf`, `zig`, `solidity`, `scss`,
  `glsl`, `vhdl`, `ada`, `apex`, `sql`, `clojure`, `nix` and `graphql` use the
  token/pair constructs. `ladl.smlf` formats MN 112 (LADL) label-style profiles.
  Newline-delimited languages (Kotlin, Swift, Scala, Groovy, Lua, Elixir, YAML, TOML,
  Shell, ...) are deliberately not modelled until the engine can preserve statement
  boundaries.
- `formatting/corpus/<id>.json` — formatting corpus fixtures (document/range/on-type
  cases with `trivia`, `crlf`, `unicode`, `malformed` and `idempotence` coverage tags,
  documented `unsupported_constructs` and optional `known_issues`); schema
  `schema/formatting-corpus.schema.json`.
- `formatting/differential/<id>.json` — differential oracle fixtures against
  reference formatters (Prettier, Black, rustfmt, gofmt, clang-format, RuboCop) with
  documented intentional differences; schema `schema/formatting-differential.schema.json`.
- `conformance/format-parity.json` — language-independent full/range/on-type
  formatting vectors shared by the Rust, Ruby, Python and TypeScript runtimes;
  schema `schema/format-parity.schema.json`.
- `benchmarks/` — deterministic benchmark inputs (e.g. `json-large.json`).
- `receipts/` — stored receipts: `benchmark-json.json`, `benchmark-competitive.json`,
  `benchmark-warm.json`, `lsp-conformance.json`, `smp-conformance.json`,
  `semantic-lint-conformance.json`, `format-conformance.json`, `load-budget.json`,
  `incremental-benchmark.json`, `language-capability-matrix.json`,
  `format-differential.json`, `format-parity.json`; `receipts/onboarding/<id>.json`
  holds the deterministic language onboarding receipts written by
  `tools/onboard_language.rb` (schema `schema/conformance-badges.schema.json` describes
  the public badge artifact below).
- `badges/` — public capability/conformance badge data derived from the capability
  matrix and conformance receipts by `tools/conformance_badges.rb`: the
  `semalume.conformance-badges` artifact `badges/index.json` (schema
  `schema/conformance-badges.schema.json`; per-language tier/profile/capabilities,
  conformance evidence, shields payload, badge endpoint path, entry digest and source
  receipt digests, canonical checksum), the registry summary badge
  `badges/summary.json` and shields.io endpoint badges `badges/languages/<id>.json`.
  Consumers verify the artifact with
  `ruby tools/conformance_badges.rb --verify badges/index.json`.
- `benchmarks/perf-budgets.json` — per-language latency (median/p95/p99), throughput
  (MB/s and tokens/s) and peak-RSS budgets for in-process warm tokenization and the nested
  `cli` fresh-process path, checked by `tools/check_perf_budget.rb` (blocking in CI).
- `benchmarks/format-perf-budgets.json` — per-language fresh-process formatting CPU
  ceilings checked by `tools/format_property.rb`.
- `tools/` — inventory/analyzer/golden harness, corpus builder, validators, runtime replay,
  end-to-end Rouge HTML+CSS equivalence comparator, semantic-lint compiler + conformance suite,
  language capability matrix builder/gate (`capability_matrix.rb`), LSP + SMP conformance
  suites, benchmark harness (fresh-process competitive and warm
  in-process engines), performance budget gate, load-budget and incremental-reparse
  benchmark drivers, formatting gates (conformance, differential oracle, deterministic
  property/fuzz and cross-runtime parity), the one-command language onboarding gate
  (`onboard_language.rb`), the public conformance-badges generator/verifier
  (`conformance_badges.rb`) and their self-tests (`test_onboard_language.rb`,
  `test_conformance_badges.rb`).

## Canonical grammar sources (parsanol/grammars SSOT)

PARG grammars are not tracked in this repository. `mapping/parsanol-grammars.json`
(`semalume.parsanol-grammars`) synchronizes the registry with `parsanol/grammars` at a
pinned commit:

- `source` — repository, branch, commit pin, deep-unit and lite-grammar counts.
- `languages.<id>` — `tokenizer` (`lite/grammars/<id>.parg`), optional `deep`
  (`grammars/<unit>.parg`, the canonical parser grammar from the ANTLR grammars-v4 port),
  scored `deep_candidates`, and the `active` profile used to materialize `<id>.parg`:
  `tokenizer` (materialized from the lite tier) or `parser` (the lite grammar is a
  projection derived from the deep grammar with `semalume-rs tailor`, committed as a derived
  source `languages/<id>/<id>.parg` and checked by `tools/tailor_lite_grammar.rb`; currently
  `abnf`, `antlr`, `bibtex`, `bicep`, `blueprint`, `bnf`, `brainfuck`, `bsl`, `capnp`, `clojure`, `cmake`, `common_lisp`, `dot`, `ebnf`, `fluent`, `go`, `html`, `http`, `java`, `javascript`, `json`, `json5`, `kql`, `ladl`, `limbo`, `lua`, `make`, `matlab`, `mf2`, `miniscript`, `postscript`, `prolog`, `promql`, `properties`, `r`, `redcode`, `rego`, `restructuredtext`, `sieve`, `smalltalk`, `snobol`, `spice`, `supercollider`, `tcl`, `terraform`, `thrift`, `tnt` and `zone`).
- `units.<unit>` — every deep grammar unit (coverage ledger plus any `grammars/*.parg` unit
  not yet in the ledger) and its mapped Semalume language.
- each `languages/<id>/manifest.json` records `grammar_source` (repository, branch, commit,
  `profile`, path, sha256) copied from the mapping. For `profile: tokenizer` the sha256 is
  the materialized file's hash; for `profile: parser` (tailored) it is the deep grammar's
  hash and `artifacts.grammar.source_hash` is the derived grammar's own hash. Parser-profile
  manifests also record a schema-validated `projection` block — the tailor tool + version,
  deep grammar/bindings/derived grammar sha256s, selector and embed counts, and a canonical
  `report_digest` over the extraction report's selector/capture sets — verified by
  `tools/tailor_lite_grammar.rb` on every run, so any selector, embed or capture change
  surfaces as manifest drift that must be reviewed (re-run the tool with `--write` after
  review).

```sh
ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --write-mapping
ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --write-manifests
ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --materialize
ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --check
ruby tools/parsanol_sync.rb --fetch-pin /tmp/parsanol-grammars --materialize --check
```

`--write-mapping` rebuilds the mapping from a local `parsanol/grammars` checkout and its
coverage ledger; `--write-manifests` writes `grammar_source` and the manifest
`artifacts.grammar.source_hash` into every language manifest; `--materialize` copies the
active grammar sources into the gitignored
`languages/<id>/<id>.parg` files after verifying their pinned sha256; `--check` verifies the
checkout matches the pin, mapping/manifest synchronization and materialized sources;
`--fetch-pin DIR` shallow-fetches the pinned commit from GitHub into `DIR` first (used by CI
so grammar sources need no sibling checkout). Materialize before running `semalume build` or
`semalume validate` in a fresh checkout. After a re-pin and `semalume build --only languages`,
`ruby tools/update_corpus_pins.rb` refreshes the corpus `grammar_checksum` /
`semantics_checksum` pins from the build index.

`mapping/tailoring-wave.json` orders the next tailoring wave (deep-grammar languages still on
the tokenizer profile) from the pinned deep-grammar coverage ledger, with fidelity-gap causes
(`ordered-choice-partial`, `ordered-choice`, `oracle-unavailable`, converter residue) first
and small parser tiers before large ones. Regenerate/verify it with:

```sh
ruby tools/tailoring_wave.rb --fetch-pin /tmp/parsanol-grammars --write
ruby tools/tailoring_wave.rb --parsanol /tmp/parsanol-grammars --check
```

CI verifies the committed wave against the pinned ledger; each language tailored from the
wave still has to pass the `projection-gate` via `tools/tailor_lite_grammar.rb --check`.


Extracting the lite tokenizer grammar from a deep grammar and appearance bindings is
implemented in the Rust engine (`semalume-rs tailor`, library module `semalume::tailor`):

```sh
semalume-rs tailor --language json \
  --deep-grammar ../parsanol/grammars/grammars/json.parg \
  --smls languages/json/json.smls \
  --out-dir /tmp/extracted/json
```

The deep grammar is the canonical source and exposes the complete CST; the `.smls` appearance
bindings select which captures and capture paths become tokens and assign their roles. The
extraction is deterministic: captures selected by `rule`, `path`, or `embed` selectors (and
the structural capture ancestors needed to keep their paths) are preserved verbatim, while
unselected capture wrappers are inlined; no corpus alignment, heuristics, or generated capture
names are involved. The command writes the projected `.parg` and `extraction-report.json`;
the `.smls` bindings are an input, not an output.

`tools/tailor_lite_grammar.rb` gates the projection on every change:

1. the committed `languages/<id>/<id>.parg` does not drift from a fresh extraction
   (`--write` refreshes it);
2. every `rule`/`path`/`embed` selector resolves to a capture the deep grammar exposes, and
   every `embed` declaration resolves to a sibling language with a `.smls` (fail-closed
   embed/delegate closure — the regression class that silently dropped html/dot embeds);
3. the manifest `projection` block (deep/bindings/derived sha256, selector and embed counts,
   canonical `report_digest`) matches the fresh extraction report, so a selector, embed or
   capture change cannot land without a reviewed manifest diff;
4. with `--artifacts-dir`, the compiled artifacts tokenize every corpus case to the golden
   token stream recorded in `corpus.json`.

## Compiled packages (build outputs)

`semalume build` (in `semalume-ruby`) compiles DSL sources into:

- `build/artifacts/languages/<id>/<id>.parg.json` — compiled PARG runtime package
  (compile-time metadata stripped: `source`, `docs`, `tests` and `lint` are removed and the
  canonical `checksum` re-derived; `byte_checksum` is sealed over the emitted bytes)
- `build/artifacts/languages/<id>/<id>.parg.meta.json` — full compile-time metadata sidecar
  (parsanol-ruby#640/#657 contract; sorted-key JSON with `kind: "parg.lint-meta"`,
  `schema_version`, `artifact_checksum` bound to the stripped artifact and optional
  `lint`/`source`/`docs`/`tests` members)
- `build/artifacts/languages/<id>/<id>.smls.json` — compiled semantics package
  (`kind: "semalume.semantics"`, pairing the grammar checksum and source hashes)
- `build/artifacts/languages/<id>/<id>.smll.json` — compiled semantic-lint package
  (`kind: "semalume.semantic-lint"`, schema `schema/semantic-lint.schema.json`; compiled by
  `ruby tools/compile_semantic_lint.rb --source languages/<id>/<id>.smll --output ...`)
- `build/artifacts/languages/<id>/<id>.package.json` — language package index for the language
- `build/artifacts/formatting/<id>.smlf.json` — compiled formatting package
  (`kind: "semalume.formatting"`)

Source directories never contain compiled JSON. `semalume build --roots .` rebuilds everything.

## Validation and conformance tools

```sh
ruby -I ../semalume-ruby/lib ../semalume-ruby/exe/semalume validate languages/<id> \
  --vocabulary vocabulary/semalume-vocabulary.json --build-dir ../build/artifacts/languages
ruby tools/compile_semantic_lint.rb --source languages/express/express.smll \
  --output ../build/artifacts/languages/express/express.smll.json
ruby tools/semantic_lint_conformance.rb --bin ../semalume-rs/target/release/semalume-rs
ruby tools/semantic_lint_conformance.rb --all --bin ../semalume-rs/target/release/semalume-rs \
  --receipt receipts/semantic-lint-conformance.json --check
ruby tools/compile_semantic_overlay.rb --source languages/json/json.smlo \
  --package ../build/artifacts/languages/json/json.package.json \
  --output ../build/artifacts/languages/json/json.smlo.json
ruby tools/semantic_overlay_conformance.rb --all \
  --bin ../semalume-rs/target/release/semalume-rs \
  --build-dir ../build/artifacts/languages \
  --receipt receipts/navigation-conformance.json --check
ruby tools/capability_matrix.rb --write      # regenerate receipts/language-capability-matrix.json
ruby tools/capability_matrix.rb --write-manifests
ruby tools/capability_matrix.rb --check      # gate manifest claims, tiers and the receipt
ruby tools/test_capability_matrix.rb
ruby tools/replay_runtimes.rb --language <id> --semalume-rs ../semalume-rs/target/release/semalume-rs
ruby tools/validate_render_e2e.rb --themes-dir ../build/artifacts --language <id> \
  --semalume-bin ../semalume-rs/target/release/semalume-rs
ruby tools/lsp_conformance.rb
ruby tools/load_budget.rb --baseline-receipt receipts/load-budget.json  # refresh the load-budget receipt
ruby tools/smp_conformance.rb
ruby tools/format_conformance.rb
ruby tools/format_differential.rb
ruby tools/format_property.rb
ruby tools/format_parity.rb --require-all
ruby tools/tailor_lite_grammar.rb --deep-grammar ../parsanol/grammars/grammars/ladl.parg \
  --semalume-bin ../semalume-rs/target/release/semalume-rs --artifacts-dir ../build/artifacts
ruby tools/tailor_lite_grammar.rb --language fluent \
  --deep-grammar ../parsanol/grammars/grammars/fluent.parg \
  --semalume-bin ../semalume-rs/target/release/semalume-rs --artifacts-dir ../build/artifacts
ruby tools/test_tailor_lite_grammar.rb
ruby tools/benchmark.rb --input benchmarks/json-large.json --iterations 25 --receipt receipts/benchmark-json.json
```

Language directory validation is provided by the Semalume tooling itself, not by a separate
validator script: `semalume validate <language-dir>` (semalume-ruby `Semalume::LanguageValidator`)
and `semalume-rs validate --language-dir <dir> --vocabulary v` (Rust `semalume::validate`) share
the same modes, diagnostic codes and messages, as do `semalume validate --classification C
--grammar G` and `semalume-rs validate --classification C --grammar G` for compiled artifact
pairs. `validate_render_e2e.rb` is the Rouge-vs-Semalume rendered-style equivalence harness, and
`validate_manifests.rb` is the JSON-Schema validator for data-distribution manifests.

### Language capability matrix, tiers and semantic-lint conformance

Every language manifest declares its capabilities at `service_model.capabilities` and carries
the derived `capability_tier`. The machine-readable matrix lives in
`receipts/language-capability-matrix.json` (`semalume.capability-matrix`, schema
`schema/capability-matrix.schema.json`) and is always re-derived from sources, manifests and
conformance receipts by `tools/capability_matrix.rb` — capability claims are never accepted on
trust:

- `highlighting` — corpus and compiled semantics source present.
- `parser` — `grammar_source.profile == "parser"` with a `projection` block (deep parser
  profile: deterministic tailored projection of the canonical deep grammar, lossless CST);
  otherwise `deferred` (tokenizer profile).
- `semantic_overlay` — `<id>.smlo` (declarative scope/definition/reference/symbol-kind
  overlay source) + `corpus/navigation-cases.json` + static validation + a passing
  navigation-conformance receipt entry covering the fixture cases through SMP and LSP;
  otherwise `deferred` with an explicit blocker in `mapping/semantic-depth-blockers.json`.
  Compiled overlays are sealed as `<id>.smlo.json` in the build tree (sibling of
  `<id>.smls.json`, auto-discovered by semalume-rs) by `tools/compile_semantic_overlay.rb`.
- `semantic_lint` — `<id>.smll` + `corpus/semantic-cases.json` + static profile validation +
  a passing semantic-lint conformance receipt entry covering every fixture case.
- `diagnostics` — syntax diagnostics; semantic diagnostics accompany `semantic_lint`.
- `navigation` — LSP/SMP navigation (`lsp+smp:generic`, or `lsp+smp:overlay` once a semantic
  overlay exists).
- `recovery` — declared syntax recovery capability.
- `embedded_languages` — `embed`, `delegate` or `literate` declarations in `<id>.smls`.
- `formatting` — `formatting/<id>.smlf` plus a passing per-language format-conformance receipt.

Derived tiers: `tokenizer` (neither deep parser profile nor semantic-lint profile), `parser`
(deep parser profile only), `lint` (semantic-lint profile over a tokenizer profile) and
`semantic` (deep parser profile plus a validated semantic-lint profile).
`mapping/priority-languages.json` lists the curated top-50 target set (`tier_target:
semantic`), and the matrix receipt reports priority coverage under `counts.priority`.
`mapping/semantic-depth-blockers.json` publishes why each remaining priority capability is
`deferred` (`parser`, `semantic_lint`, `semantic_overlay`) with its owner (for example
missing upstream deep grammars, deep-grammar entry/capture/skip defects, token-layer capture
gaps, embedded compiled plans in semalume-rs, and flat CSTs without declaration/scope
captures); `tools/capability_matrix.rb --check` fails if a
deferred priority capability has no matching blocker or a blocker remains for an available
capability. Semantic-lint profiles are present for `dart`, `express`, `graphql`, `ini`,
`json`, `ladl`, `markdown`, `mf2`, `protobuf`, `csharp`, `groovy`, `julia`, `powershell`,
`scala` and `systemverilog`; navigation conformance covers the priority languages with a
committed overlay and `corpus/navigation-cases.json` fixture (`receipts/navigation-conformance.json`).

```sh
ruby tools/capability_matrix.rb --write-manifests  # sync claims/tier into every manifest
ruby tools/capability_matrix.rb --write            # regenerate the published matrix receipt
ruby tools/capability_matrix.rb --check            # gate manifests, claims and receipt (CI)
ruby tools/test_capability_matrix.rb               # self-test on a synthetic registry fixture
```

`tools/semantic_lint_conformance.rb --all` runs every `languages/<id>/<id>.smll` profile
through the static checks, the semalume-rs `lint` CLI and the LSP/SMP adapters against the
language's `corpus/semantic-cases.json` fixtures and writes the aggregate receipt
`receipts/semantic-lint-conformance.json`; `--check` verifies the committed receipt matches a
fresh run. CI runs this in the dedicated `semantic-lint` job.

`tools/semantic_overlay_conformance.rb --all` compiles every `languages/<id>/<id>.smlo`
overlay source against the build package, verifies the sealed `<id>.smlo.json` pairing and
checksum, and exercises `corpus/navigation-cases.json` through SMP (`smp/workspaceSymbols`,
`smp/definition`, `smp/references`, `smp/rename`) and LSP (`workspace/symbol`,
`textDocument/documentSymbol`, `textDocument/definition`, `textDocument/references`,
`textDocument/rename`) against the auto-discovered overlay in the build directory. It writes
`receipts/navigation-conformance.json`; CI runs this in the dedicated `semantic-overlay` job.

Language refs in `semalume.bundle` and `semalume.registry` may carry the optional
`capability_tier` and `capabilities` status map copied from the language manifest.

### SML4 block formatting models

`semalume_formatting` accepts block-document constructs alongside the token constructs:

- `block heading { marker "#" max_level 6 space_after true trim_indent true }` — heading
  normalization (marker level ≤ max_level, single space after markers, trailing whitespace).
- `block fence { marker "```" min_length 3 allow_info true }` — fenced verbatim regions
  (content untouched, fence delimiter tracked by matching run length).
- `block list { bullets "-" "*" ordered "." repeat false indent "content" }` — list item
  marker normalization and continuation indentation to the content column (`repeat` allows
  AsciiDoc `*`/`**`/`.`/`..` markers).
- `block table { delimiter "|" align_columns true }` — pipe-table column alignment;
  separator cells are preserved verbatim.
- `block callout { open "<" close ">" align_columns true }` — aligns trailing callout
  markers (`<1>`, `<2>`) at a common column inside listing blocks.

Block formatting is line-oriented, deterministic, minimal (one edit), idempotent and
token/trivia-preserving (only whitespace changes); malformed input (`invalid` tokens or
partial fence ranges) is left untouched. `tools/format_conformance.rb` exercises
`formatting/corpus/*.json` over full/range/on-type formatting for all 33 models (validated
against `schema/formatting-corpus.schema.json` with required category coverage and
`known_issues` accounting). The full formatting quality gate also includes
`tools/format_differential.rb` (recorded reference-formatter oracle with documented
intentional differences), `tools/format_property.rb` (seeded mutation/truncation
properties plus CPU-latency budgets from `benchmarks/format-perf-budgets.json`) and
`tools/format_parity.rb` (byte-identical formatting across Rust, Ruby, Python and
TypeScript over `conformance/format-parity.json`). See `formatting/README.md` for the
model catalog and documented unsupported constructs; CI runs these gates in
`.github/workflows/formatting.yml`.

Tools read compiled packages from `../build/artifacts/languages/` (override with `--build-dir`) and
themes from `../build/artifacts/themes/`. `replay_runtimes.rb` computes the embedded-language
dependency closure from the compiled semantics packages and passes it to the Rust, Ruby/Magnus,
Python/PyO3 and TypeScript/wasm runtimes.

## Contributing, language onboarding and public conformance badges

Contributor and reviewer workflows are documented in `docs/`:

- `docs/contributing.md` — adding or extending a language with the one-command
  onboarding flow (`tools/onboard_language.rb`), provenance/licensing rules, `.smls`
  bindings, corpus rules, receipts, migration sources and the PR checklist.
- `docs/reviewing.md` — reviewer responsibilities, reproducibility commands, checklists
  per change type and red flags.
- `docs/governance.md` — open governance, versioning of the SML specifications and the
  vocabulary, capability tiers/matrix, the public conformance-badge artifact, releases
  and deprecation.
- `docs/migration/` — migration guides from Pygments, Rouge, TextMate and tree-sitter
  grammars; missing deep grammars are requested with the "Missing deep grammar" issue
  template.

One local command runs the same language gates as CI:

```sh
ruby tools/onboard_language.rb --language <id> --check
ruby tools/onboard_language.rb --language <id> --from template --input <contribution> --root . --write
ruby tools/onboard_language.rb --language demo --from fixture --input fixtures/onboarding/dry_run \
  --root <registry-root> --dry-run --out /tmp/staged-registry
ruby tools/test_onboard_language.rb     # synthetic registry + dry-run contribution fixtures
```

`--check` validates layout, manifest schema/contract, provenance and licenses,
`grammar_source` vs `mapping/parsanol-grammars.json`, parser-profile projection
provenance, `.smls` bindings against the vocabulary, corpus schema/sync/token coverage,
the derived capability matrix and receipt, and `receipts/onboarding/<id>.json`
(`--require-receipt` enforces the receipt; CI requires it for newly added languages).
Engine-dependent projection/token checks run when a deep grammar and `semalume-rs`
binary are available and are skipped otherwise (the CI `projection-gate` and `validate`
jobs cover them).

Public capability matrix and conformance badges are machine-readable and published from
this repository:

- `receipts/language-capability-matrix.json` (`semalume.capability-matrix`) — the derived
  per-language capability matrix and tiers.
- `badges/index.json` (`semalume.conformance-badges`) — verifiable conformance-badge
  artifact with per-language badge payloads, conformance evidence, entry digests,
  source receipt digests and canonical checksum; `badges/summary.json` and
  `badges/languages/<id>.json` are shields.io endpoint payloads:
  `https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/semalume/grammars/main/badges/languages/<id>.json`.
- Regenerate/gate: `ruby tools/conformance_badges.rb --write` / `--check`; verify a
  published artifact with `ruby tools/conformance_badges.rb --verify badges/index.json`
  (add `--root .` in a checkout to also verify source receipt digests and a fresh
  capability-matrix derivation).

## Competitive benchmarks

`tools/benchmark_competitive.rb` measures Semalume against the Pygments, Rouge,
Tree-sitter, Shiki, Syntect, `@pierre/highlights` (WASM SIMD lexer) and
`@2018kguo/rill-highlight` (Rust→WASM Shiki port) reference baselines on shared
corpus inputs, deterministic synthetic inputs generated by repeating valid
corpus text to ~50 KB, and a deterministic LLM-fence streaming workload.
Default languages are `json`, `markdown`, `adoc`, `ruby`, `python`, `html`,
`css`, `javascript`, `xml`, `yaml`, `sql`, `rust`, `java`, `c`, `cpp`, `go` and
`typescript` (override with `--languages`).

Every measurement carries explicit methodology labels (`method`, `backend`,
`method_class`, `kind`, `includes_process_startup`, `includes_artifact_load`,
`includes_output_serialization`):

- Semalume Rust CLI tokenize (`fresh_process_per_run`, includes process start,
  artifact load and stdout serialization) — recorded separately and never used
  for fair speedup ratios.
- Semalume Rust in-process paths (`in_process_warm`): `tokenize_bench` Auto
  backend (registered/embedded compiled plan when available, interpreter
  fallback), `compiled_bench` explicit compiled plan and explicit interpreter
  backends with byte-identical token parity assertion, compiled plan cold-load
  latency (`in_process_plan_load`), parse/binding phase breakdown and CPU time.
- Semalume streaming tokenizer (`streaming_chunks_in_process_warm`, strategies
  `stateful_append` via `StreamingTokenizer` and `restart_per_chunk` full-prefix
  tokenization), measured by the `stream_bench` example in semalume-rs
  (`--stream-bench`, built with `cargo build --release --examples`). Token
  parity between the stateful session and full-prefix tokenization is verified
  after every chunk of the first warmup round.
- Ruby/Magnus, Python/PyO3 and TypeScript/wasm runtimes per language/workload
  (`--runtimes`, default all; pass `--runtimes none` to skip), including
  embedded-language closure payloads and compiled plan registration where the
  runtime supports it (with recorded fallback when it does not). They also
  contribute `restart_per_chunk` streaming records.
- Reference baselines labelled by kind: Pygments and Rouge (`lexer`),
  Tree-sitter (`parser`), Shiki, Syntect, `@pierre/highlights` and
  `@2018kguo/rill-highlight` (`highlighter`). The Node peers are skipped with a
  reason unless their module paths are configured (`--pierre-module` /
  `PIERRE_MODULE`, `--rill-module` / `RILL_MODULE`, `--shiki-module` /
  `SHIKI_MODULE`; a package directory or ESM entry file is accepted).
- Parallel batch throughput (`in_process_batch`: sequential vs parallel
  `Lexicon::tokenize_batch`, `--[no-]concurrency`, `--parallel-documents`).
- Cold vs warm artifact/plan load on a tiny JSON corpus case, formatting
  latency (full and range) for JSON (`json-large.json`) and each selected
  language with a formatting model and corpus fixture, and binary/wasm/peer
  package artifact byte sizes.

Each record reports latency (`median_ms`, `p50_ms`, `p95_ms`, `p99_ms`, `min_ms`,
`max_ms`, `mean_ms`, `stdev_ms`, all raw `samples_ms`), throughput
(`mb_per_second`, `tokens_per_second`), memory (`peak_rss_bytes` from
`/usr/bin/time` and/or the runtime's own report, runtime-reported `rss_bytes`,
unified `memory_bytes`/`memory_kind`, and for WASM peers
`wasm_linear_memory_bytes`/`peak`/`max`/`pages` sampled through
`WebAssembly.Memory`/`Instance`/`instantiate` hooks, plus JS heap and external
memory counters for Node peers), input byte count and SHA-256, plus cold-start
fields (`runtime_init_ms`, `first_tokenize_ms`, `first_vs_warm_ratio`, plan
load). Peer package sizes and wasm bundle bytes are recorded under `artifacts`
(`pierre_highlights`, `rill_highlight`, `shiki`).

### Streaming (LLM fence) workload

`measurements.streaming.<language>.<engine>` records a growing code body fed in
fixed-size UTF-8 chunks (`--stream-input-bytes` default 8192,
`--stream-chunk-bytes` default 512, `--stream-rounds` default 3,
`--stream-warmup` default 1). The streaming input is a deterministic prefix of
the large input (`inputs.<language>.stream`, kind `llm_fence_body_prefix`)
representing the code body of an LLM markdown fence; the constant fence framing
is excluded from the timed code-highlighter chunks. Each record labels its
`strategy`:

- `stateful_chunk_stream` — `@pierre/highlights` `StreamTokenizer.pushCode`
  keeps lexer state between chunks.
- `live_append` — `@pierre/highlights` `LiveTokenizer.applyEdits` incremental
  document edits.
- `incremental_prefix_reuse` — `@2018kguo/rill-highlight` Streamdown plugin
  `highlightSync` on a growing prefix (completed-line reuse).
- `restart_per_chunk` — full re-tokenization of the growing prefix every chunk
  (Shiki-style baseline; Shiki, rill, Pygments, Rouge, the Semalume runtimes
  and the Semalume `restart_per_chunk` strategy).

Streaming records report per-chunk latency percentiles (`samples_ms`,
`median_ms`, `p50_ms`, `p95_ms`, `p99_ms`), time to first token (`ttft_ms`,
`ttft_samples_ms`), round total latency (`total_ms`, `round_total_ms`),
throughput (`mb_per_second`, `tokens_per_second`), `chunks`, `chunk_bytes`,
`rounds`, `tokens` and memory fields. Different strategies are labelled and are
not mixed in speedup claims. Syntect and Tree-sitter expose no streaming chunk
mode in this harness and are recorded under `skipped`.

### Deterministic aggregation and memory

All aggregates are pure functions of the recorded raw samples
(`methodology.aggregation`): `p50/p95/p99` use linear interpolation,
`median_ms` is the even-count midpoint, `mean_ms` is the arithmetic mean,
`stdev_ms` is the population standard deviation, all rounded to 4 decimals;
`mb_per_second` uses decimal megabytes over the median (or streaming total) and
`tokens_per_second` uses each engine's own token count. Every record carries an
`aggregation` block (`sample_count`, method names) and
`tools/check_perf_budget.rb --verify-aggregation` recomputes every statistic
from `samples_ms`/`chunk_samples_ms` and fails on any mismatch.

Memory is reported as process peak RSS (from `/usr/bin/time` where available
and/or the runtime's own peak-RSS report), WASM linear memory for WASM peers
(sum of tracked linear memories, high-water sampled after warmup and after the
measured loop; pages = bytes / 65536), and bundle bytes in `artifacts`.
Per-allocation memory and JS heap detail are not measured.

### Quiet-host enforcement

`quiet_host` is true only when every recorded load-average sample
(preflight/start/after_tokenize/after each language/end) is at or below
`max(cpu_count * max_load_factor, 1.0)` (factor default `0.5`; override with
`--max-load-factor` or an absolute `--quiet-threshold`). `--require-quiet`
performs a preflight load check and retries up to `--quiet-retries` times
spaced by `--quiet-retry-delay` seconds (default 0 retries, 30 s) before
measuring; if the host is still contended it fails without writing a receipt. A
mid-run contended verdict also fails (and the whole measurement retries when
`--quiet-retries` > 0) instead of writing a contended receipt. The receipt
records the threshold, all load samples, `contention` verdict/peak/preflight
fields and provenance (`os`, kernel, CPU model, memory, toolchain and peer
versions, git commits/dirty state for grammars and semalume-rs, CI identifiers
when present, binary sizes and SHA-256s, input SHA-256s). The budget gate
re-derives the verdict from the recorded samples and rejects contended or
unverifiable competitive receipts, so contention can never silently pass.

### Before/after comparison

Pass `--baseline-receipt PATH` (for example the previously committed receipt)
to record `baseline_comparison`: per language/input kind it pairs
`before_median_ms` (baseline) with `after_median_ms` (this receipt) for the
primary Semalume engine, with `speedup`, `delta_pct` and a `comparable` flag
(false when the baseline lacked the primary engine and fell back to the CLI
method). The baseline's `generated_at`, schema and `quiet_host` status are
recorded alongside.

### Running

Refresh the receipt on a quiet host (build the Rust CLI examples, including
`stream_bench`, first; install the Node peers if desired):

```sh
(cd ../semalume-rs && cargo build --release --examples)
npm install --prefix /tmp/semalume-peers @pierre/highlights@0.7.0 @2018kguo/rill-highlight@0.1.0 shiki@4.8.2
ruby tools/benchmark_competitive.rb --iterations 10 --warmup 3 \
  --require-quiet --quiet-retries 5 --quiet-retry-delay 30 \
  --pierre-module /tmp/semalume-peers/node_modules/@pierre/highlights \
  --rill-module /tmp/semalume-peers/node_modules/@2018kguo/rill-highlight \
  --shiki-module /tmp/semalume-peers/node_modules/shiki/dist/index.mjs \
  --baseline-receipt receipts/benchmark-competitive.json \
  --out benchmarks/competitive \
  --receipt receipts/benchmark-competitive.json
```

Quiet-host receipts on GitHub-hosted runners: dispatch the `benchmark`
workflow (`.github/workflows/benchmark.yml`, `workflow_dispatch`). It builds the
benchmark-language artifacts, the semalume-rs CLI and examples (including
`stream_bench`), the Ruby/Python/TypeScript runtimes and the Node peers, runs
the harness with `--require-quiet --quiet-retries 10`, re-verifies the receipt
with `tools/check_perf_budget.rb --strict-metrics --all-input-kinds
--verify-aggregation --require-quiet`, and uploads the receipt artifact.

Absent optional binaries/modules are skipped with reasons (`--tokenize-bench`,
`--compiled-bench`, `--parallel-bench`, `--stream-bench`, `--plan-dir`,
`--compiled-dir`, `--tsbench`, `--syntect-bench`, `--shiki-module`,
`--pierre-module`, `--rill-module`). Compiled plans are measured where a plan
file exists (embedded top-language plans or configured plan directories); inputs
the compiled plan cannot cover (e.g. malformed corpus text) are recorded under
`skipped` and Auto falls back to the interpreter. Browser wasm is not executed
in this CLI harness; Node/wasm startup/memory and binary/wasm byte sizes are
recorded instead. Incremental reparse, workspace/LSP/SMP request latency and
semantic-token workloads live in their own receipts
(`incremental-benchmark.json`, `lsp-conformance.json`,
`smp-conformance.json`).

The JSON receipt (`kind: semalume.competitive-benchmark-receipt`,
`schema_version: 1.3.0`, validated by `schema/benchmark-competitive.schema.json`)
records methodology definitions (including a documentation link and
aggregation/quiet-host/streaming definitions), input metadata (including
`stream`), plan metadata, per-engine samples/percentiles/throughput/memory,
`measurements.streaming`, `baseline_comparison`, `skipped` entries with reasons,
limitations and `waiver_or_plan` (`status: contended_host` when the host was
not quiet; the gate rejects such receipts).

### Budget gating

`benchmarks/perf-budgets.json` (`schema/perf-budgets.schema.json`) defines,
per language:

- top-level `max_median_ms`, `max_p95_ms`, `min_mb_per_second`,
  `min_tokens_per_second`, `max_peak_rss_bytes` (and optional
  `max_wasm_linear_memory_bytes`) for in-process warm tokenization, plus the
  nested `cli` object for fresh-process CLI runs;
- `input_kinds.<kind>` explicit thresholds per input kind: `large` and
  `corpus` hold the tokenize/CLI ceilings, `streaming` holds `max_ttft_ms`,
  `max_total_ms`, `min_mb_per_second`, `min_tokens_per_second`,
  `max_peak_rss_bytes` and `max_wasm_linear_memory_bytes` for the primary
  streaming engine (`semalume_rs_stateful_append`, falling back to
  `semalume_rs_restart_per_chunk`).

Thresholds are deliberately generous (~3-4× above expected quiet-host
measurements) to absorb CI hardware variance while catching gross regressions;
update them intentionally alongside a quiet-host receipt.

`tools/check_perf_budget.rb` accepts warm receipts, competitive receipts and
single `tokenize_bench` results. For competitive receipts it:

- requires a verifiable quiet-host verdict (`--[no-]require-quiet`, default on)
  and fails on contended, missing or self-inconsistent load samples;
- checks the primary in-process Semalume engine (compiled, Auto, interpreter,
  then runtime) per language and input kind, the CLI path against the `cli`
  budget and the primary streaming engine against the `streaming` budget
  (`--all-input-kinds` checks every kind present in the receipt; the default
  checks `large`);
- recomputes every aggregate from raw samples under `--verify-aggregation`;
- fails when a budgeted metric is missing under `--strict-metrics`.

CI runs the gate against the stored warm and competitive receipts and validates
budgets/receipt schemas:

```sh
ruby tools/check_perf_budget.rb --receipt receipts/benchmark-warm.json
ruby tools/check_perf_budget.rb --receipt receipts/benchmark-competitive.json \
  --strict-metrics --all-input-kinds --verify-aggregation --require-quiet
```

## Ecosystem importers (TextMate, Prism/Lezer, tree-sitter, ANTLR)

Migration converters map external grammar/token formats onto Semalume roles with
deterministic `semalume.ecosystem-map` reports:

```sh
ruby tools/ecosystem/textmate_scopes.rb --input fixtures/ecosystem/textmate/scopes.txt --output map.json
ruby tools/ecosystem/prism_lezer.rb --ecosystem prism --input fixtures/ecosystem/prism/tokens.txt --output map.json
ruby tools/ecosystem/prism_lezer.rb --ecosystem lezer --input fixtures/ecosystem/lezer/tags.txt --output map.json
ruby tools/ecosystem/treesitter_highlights.rb --input fixtures/ecosystem/treesitter/highlights.scm --output map.json
ruby tools/ecosystem/antlr_lexer.rb --input fixtures/ecosystem/antlr/SampleLexer.g4 --out-dir /tmp/scaffold
ruby tools/test_ecosystem_importers.rb
```

- `textmate_scopes.rb` resolves TextMate scope selectors by exact match then longest dotted
  prefix (descendant selectors take the last component; leading `-` stripped).
- `prism_lezer.rb` maps Prism CSS token classes (optional `token.`/`.token.` prefix, dotted
  prefix fallback) and Lezer/highlight tags (optional `tags.` prefix, exact function-style
  tags such as `function(variableName)`).
- `treesitter_highlights.rb` extracts captures (and `(node ...) @capture` associations) from a
  `highlights.scm` query, maps them through `treesitter-captures.tsv`, and reports
  `unmapped_captures`.
- `antlr_lexer.rb` translates simple ANTLR4 lexer grammars into a scaffold language:
  `<id>.parg` (literals, sets/ranges, `~negation`, `.`, groups, `|`, `? * +`, non-greedy
  `.*? <literal>` bounded scans, fragment references, `document` entry), `<id>.smls`
  (token-name role regex table, default `other` with `unmapped_tokens`), and
  `<id>.antlr-report.json` (hidden/skip channels, warnings, documented deviations: ANTLR
  longest-match vs PARG ordered choice).
- `test_ecosystem_importers.rb` runs every converter on its fixture, asserts the mapped
  roles against the vocabulary and compiles the ANTLR scaffold PARG + semantics when
  semalume-ruby/parsanol are available.

## Data distribution bundle and registry

The data distribution formats (contract v1) are plain canonical-JSON manifests validated by
`schema/*.schema.json`:

- `semalume.bundle` (`semalume.bundle.json`) — self-contained bundle: copies every
  language's `package`/`parg`/`smls` files, themes, formatting packages and `vocabulary.json`,
  lists Refs sorted by `(kind, id)` with file hashes + content-addressed object URLs, and carries
  a canonical manifest checksum and `runtime_compat` range. Language Refs may carry an optional
  `compiled` file role pointing at a canonical `semalume.compiled-plan` JSON artifact
  (`schema/compiled-plan.schema.json`); legacy manifests without the role remain valid.
- `semalume.compiled-plan` — canonical data-only tokenizer plan produced by
  `semalume-codegen` (`kind`, `plan_format_version`, `sources` provenance,
  `char_classes`, `languages`, canonical `checksum`).
- `semalume.collection` — named version constraints (`*`, `^`, `~`, `>= <= > < = !=`
  comma conjunctions, aliases, `include_embedded`).
- `semalume.lock` — pinned resolution of a collection (exact versions, checksums,
  `grammar_checksum`/`source_hash`/`embedded` for languages), sorted by `(kind, id)`.
- `semalume.registry` (`index.json`) — bundles, artifact Refs with URLs + `file_sha256`,
  vocabulary, license aggregation and provenance list.
- `semalume.register` (`semalume.register.json`) — portable routing table mapping
  application grammar/theme/formatting keys to artifact ids and fetch sources (`bundle`
  manifest or `registry` index locations, with optional `mirrors`), plus optional
  `default_source` fallback and per-binding version constraints; consumed by the
  semalume-ts `RegisterLoader` for lazy on-demand downloads in browsers and Node.
- `semalume.cache-index` — shared cache layout index (`<cache>/index.json`).

```sh
ruby tools/build_bundle.rb --artifacts ../build/artifacts --out dist/bundle \
  --bundle-version 1.0.0 --runtime-min 0.1.0 --runtime-max 1.0.0 \
  --tarball dist/1.0.0.tar.gz
ruby tools/resolve_collection.rb --collection <collection>.json \
  --bundle dist/bundle --out semalume.lock.json
ruby tools/resolve_collection.rb --collection <collection>.json \
  --bundle dist/bundle --verify semalume.lock.json
ruby tools/build_registry.rb --bundle-dir dist/bundle --tarball dist/1.0.0.tar.gz \
  --out dist/index.json --registry-version 1.0.0
ruby tools/validate_manifests.rb dist/bundle/semalume.bundle.json dist/index.json
ruby tools/test_data_distribution.rb
```

`build_bundle.rb` defaults to the sibling `../build/artifacts` and `../themes` directories
(this repository for grammars) and `https://www.semalume.org/data` as the object URL base;
all paths/URLs are overridable with flags. Pass `--compiled-dir DIR` to attach validated
`<id>.compiled.json` (or `<id>.plan.json`) plans to matching language entries; plans are
verified against schema, canonical checksum, and language provenance before packaging.
The tarball is deterministic (sorted files, mtime=0, uid/gid=0). Local build outputs go to
`dist/` (gitignored).

### Canonical data build (single compiler pass)

`.github/workflows/data-build.yml` is the reusable canonical data-build pipeline. It compiles
the full registry once (semalume-ruby compiler, pinned parsanol, grammar/themes sources
pinned to explicit commits), generates canonical `semalume.compiled-plan` artifacts with
semalume-codegen for every language with compiled artifacts (`compiled_languages` defaults
to `all`; a comma-separated id list selects a subset), fails the build if any language's
plan fails, packages those plans in the artifact tree (and optional `compiled`
bundle/registry roles),
builds the bundle + registry index from that single compilation, and emits one
`semalume-data` artifact:

```
semalume-data/
  manifest.json   semalume.data-build: source commits, tool versions,
                  provenance pointers (attestation subjects, reproducibility
                  entry point), per-file sha256/bytes, tree digests and
                  manifest checksum
  SHA256SUMS      sha256sum -c compatible checksums for every payload file
  artifacts/...   compiled artifacts packaged into the Ruby gem
  registry/...    bundles/<version>/... + bundles/<version>.tar.gz + index.json
```

`tools/data_manifest.rb` builds and verifies the manifest, including the
`provenance` block recording the attestation subjects (`manifest.json`,
`SHA256SUMS`, `registry/index.json`, the bundle manifest and the bundle
tarball) and the reproducibility workflow:

```sh
ruby tools/data_manifest.rb create --root canonical/semalume-data \
  --out canonical/semalume-data/manifest.json \
  --bundle-version 1.0.0 --registry-version 1.0.0 \
  --source grammars=semalume/grammars@<sha> \
  --tool compiler=<version> --tool parsanol=1.8.20.7
ruby tools/data_manifest.rb verify --root canonical/semalume-data
```

With `attest: true` the manifest, `SHA256SUMS`, registry index, bundle
manifest and bundle tarball are signed with GitHub artifact attestations
(Sigstore, SLSA build provenance predicate
`https://slsa.dev/provenance/v1`) in the calling repository; the
`verify-attestation` job re-downloads the artifact, verifies `SHA256SUMS`, and
verifies every attestation before the workflow succeeds. Consumers verify the
artifact before use:

```sh
(cd semalume-data && sha256sum -c SHA256SUMS)
# --signer-workflow names the reusable workflow that signed the attestation
# (required when the build ran in a caller repository such as semalume-ruby).
gh attestation verify semalume-data/manifest.json --repo semalume/grammars \
  --signer-workflow semalume/grammars/.github/workflows/data-build.yml
gh attestation verify semalume-data/registry/index.json --repo semalume/grammars \
  --signer-workflow semalume/grammars/.github/workflows/data-build.yml
gh attestation verify semalume-data/registry/bundles/<bundle_version>.tar.gz --repo semalume/grammars \
  --signer-workflow semalume/grammars/.github/workflows/data-build.yml
```

The canonical data build is reproducible: sources are pinned to commits, the
manifest is canonical JSON, and the bundle tarball is sorted with mtime 0 and
uid/gid 0. `.github/workflows/reproducibility.yml` (weekly schedule and
`workflow_dispatch`) resolves all five source repositories to commits, runs
two independent cache-free data builds
(`use_cache: false`, distinct `artifact_name`s), and fails unless every file in
both `semalume-data` artifacts — manifests, checksums, artifacts tree,
registry tree and tarball — is byte-identical. See
`semalume/.github/PROVENANCE.md` for the organization policy and documented
limitations.

Consumers of the same workflow/artifact:

- `registry.yml` (push to `main` / `workflow_dispatch`) calls `data-build.yml` with
  `attest: true`, then dispatches the site snapshot refresh with the run id.
- `semalume-ruby` `gem-build.yml` calls `data-build.yml` and installs `artifacts/` via
  `.github/scripts/install-data-artifact.sh` (manifest checksum + SHA256SUMS verified) for the
  platform/source gem builds and release.
- `semalume-ruby` `ci.yml` calls `data-build.yml`; the runtime job runs the Catalog/data specs
  against the downloaded canonical `artifacts/`.
- `semalume.github.io` `refresh-data.yml` verifies `SHA256SUMS` + attestation, then refreshes
  `public/data/` + `src/data/data-distribution.json` from `registry/`.
