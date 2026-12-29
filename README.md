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
  schemas, plus the data distribution schemas: `bundle.schema.json` (`semalume.bundle`),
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
- `mapping/ecosystem/` — external token-taxonomy mappings (`textmate-scopes.tsv`,
  `prism-tokens.tsv`, `lezer-tags.tsv`, `treesitter-captures.tsv`,
  `antlr-token-roles.tsv`) onto canonical Semalume semantic roles.
- `fixtures/ecosystem/` — importer fixtures (`textmate/scopes.txt`, `prism/tokens.txt`,
  `lezer/tags.txt`, `treesitter/highlights.scm`, `antlr/SampleLexer.g4`).
- `formatting/<id>.smlf` — formatting DSL sources (`semalume_formatting "<id>" { ... }`).
  `json.smlf` uses the token/pair constructs; `markdown.smlf` and `adoc.smlf` use the SML4
  block constructs (`block heading`, `block fence`, `block list`, `block table`,
  `block callout`) for block-document formatting. The brace-language models `javascript`,
  `typescript`, `css`, `java`, `c`, `cpp`, `go`, `rust` and `php` use the token/pair
  constructs (`{}`, `[]`, `()` pairs, `,`/`;` separators, `:` spacing, `.`/`,`/`;` no-space,
  `}`/`]`/`;`/newline on-type triggers, 2-space indent). `ladl.smlf` formats MN 112 (LADL)
  label-style profiles (`{}`/`[]`/`()` pairs, `,` separators, compact `ref:(Name)`
  references, 2-space indent).
- `formatting/corpus/<id>.json` — formatting corpus fixtures (document/range/on-type cases).
- `benchmarks/` — deterministic benchmark inputs (e.g. `json-large.json`).
- `receipts/` — stored receipts: `benchmark-json.json`, `benchmark-competitive.json`,
  `benchmark-warm.json`, `lsp-conformance.json`, `smp-conformance.json`,
  `semantic-lint-conformance.json`, `format-conformance.json`, `load-budget.json`,
  `incremental-benchmark.json`.
- `benchmarks/perf-budgets.json` — per-language warm-tokenize regression ceilings checked
  by `tools/check_perf_budget.rb`.
- `tools/` — inventory/analyzer/golden harness, corpus builder, validators, runtime replay,
  end-to-end Rouge HTML+CSS equivalence comparator, semantic-lint compiler + conformance suite,
  LSP + SMP conformance suites, benchmark harness (fresh-process competitive and warm
  in-process engines), performance budget gate, load-budget and incremental-reparse
  benchmark drivers.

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
ruby tools/replay_runtimes.rb --language <id> --semalume-rs ../semalume-rs/target/release/semalume-rs
ruby tools/validate_render_e2e.rb --themes-dir ../build/artifacts --language <id> \
  --semalume-bin ../semalume-rs/target/release/semalume-rs
ruby tools/lsp_conformance.rb
ruby tools/load_budget.rb --baseline-receipt receipts/load-budget.json  # refresh the load-budget receipt
ruby tools/smp_conformance.rb
ruby tools/format_conformance.rb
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
`formatting/corpus/*.json` over full/range/on-type formatting.

Tools read compiled packages from `../build/artifacts/languages/` (override with `--build-dir`) and
themes from `../build/artifacts/themes/`. `replay_runtimes.rb` computes the embedded-language
dependency closure from the compiled semantics packages and passes it to the Rust, Ruby/Magnus,
Python/PyO3 and TypeScript/wasm runtimes.

## Competitive benchmarks

`tools/benchmark_competitive.rb` measures Semalume tokenization against the
Pygments and Rouge reference lexers on shared corpus inputs and deterministic
synthetic inputs generated by repeating valid corpus text to ~50 KB (for
`json`, `markdown`, `adoc`, `ruby`, `python` by default). It reports:

- Semalume Rust CLI tokenize latency/throughput (median of timed fresh-process
  runs, with MB/s and tokens/s) and Pygments/Rouge in-process timings on the
  same inputs, plus speedups (`reference median_ms / Semalume median_ms`).
- Cold vs warm artifact load on a tiny JSON corpus case: fresh CLI process
  timing, in-process runtime construction/first-tokenize/warm timings for
  Ruby/Magnus, Python/PyO3 and TypeScript/wasm, and the Rust engine example.
- Semalume JSON formatting latency with `json.smlf` (full document and range)
  on `benchmarks/json-large.json`.
- Four-runtime tokenize timings for JSON (Rust CLI, Ruby runtime, Python
  runtime, Node/wasm).

Run it from the `grammars` directory with `--iterations`, `--languages`,
`--receipt` and `--out` (generated inputs directory) as needed:

```sh
ruby tools/benchmark_competitive.rb --iterations 3 \
  --languages json,markdown,adoc,ruby,python \
  --out benchmarks/competitive --receipt receipts/benchmark-competitive.json
```

The JSON receipt (`kind: semalume.competitive-benchmark-receipt`,
`schema_version: 1.0.0`) records input paths/byte counts/SHA-256, machine and
toolchain metadata (including Rust version, CPU count, OS and load average),
per-engine samples and medians, skipped baselines with reasons, limitations,
and a `waiver_or_plan`. Semalume CLI/format timings include fresh-process
startup, artifact load and output serialization; references are in-process
warm timings, so ratios are conservative for Semalume. Installed Pygments
and Rouge have no AsciiDoc lexer, so AsciiDoc reference speedups are recorded
as null/skipped.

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
                  per-file sha256/bytes, tree digests and manifest checksum
  SHA256SUMS      sha256sum -c compatible checksums for every payload file
  artifacts/...   compiled artifacts packaged into the Ruby gem
  registry/...    bundles/<version>/... + bundles/<version>.tar.gz + index.json
```

`tools/data_manifest.rb` builds and verifies the manifest:

```sh
ruby tools/data_manifest.rb create --root canonical/semalume-data \
  --out canonical/semalume-data/manifest.json \
  --bundle-version 1.0.0 --registry-version 1.0.0 \
  --source grammars=semalume/grammars@<sha> \
  --tool compiler=<version> --tool parsanol=1.8.20.7
ruby tools/data_manifest.rb verify --root canonical/semalume-data
```

With `attest: true` the manifest is signed with a GitHub artifact attestation (Sigstore).
Consumers verify the artifact before use:

```sh
(cd semalume-data && sha256sum -c SHA256SUMS)
gh attestation verify semalume-data/manifest.json --repo semalume/grammars
```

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
