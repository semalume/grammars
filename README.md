# grammars
Semalume code-language grammar registry: PARG grammars, Semalume semantics sources, golden
corpora, formatting sources, and port/conformance tooling. Source trees hold DSL sources only;
compiled packages are build outputs under `../build/artifacts/`.

## Layout

- `languages/<id>/` — one directory per ported language:
  - `<id>.parg` — PARG grammar DSL source (compiled in-process by Parsanol)
  - `<id>.smls` — semantics DSL source
    (`semalume_semantics "1.0" language <id> { grammar "<id>.parg" entry "main" ... }`; embeds use
    `embed <capture> with grammar "../<nested>/<nested>.parg" entry "main"`)
  - `<id>.smll` — declarative semantic-lint DSL source
    (`semalume_semantic_lint "1.0" language <id> { ... }`, optional). Rules select CST leaves by
    capture/path selectors and evaluate generic analysis kinds (`duplicate-declaration`,
    `unresolved-reference`, `cycle`, `label-pattern`, `duplicate-label`, `extended-type`,
    `relation-reference`); a `catalogue` block documents implemented and planned rule codes.
  - `manifest.json` — identity, aliases, filenames, MIME types, service model, provenance
    (Rouge MIT + Pygments BSD-2-Clause notice), DSL source references + source hashes, corpus
    reference
  - `corpus/cases.json` + `corpus/corpus.json` — byte-covering golden token streams with the
    compiled package checksum pins (`grammar_checksum`, `semantics_checksum`)
  - `corpus/semantic-cases.json` — semantic-lint fixture documents with expected rule codes
    (when a `.smll` profile exists)
  - `intentional-differences.json` — documented semantic deviations vs Rouge (when any)
- `vocabulary/semalume-vocabulary.json` — canonical semantic roles + modifiers.
- `schema/` — manifest, semantics package, semantic-lint package, corpus, formatting
  schemas, plus the data distribution schemas: `bundle.schema.json` (`semalume.bundle`),
  `collection.schema.json` (`semalume.collection`), `lockfile.schema.json` (`semalume.lock`),
  `registry.schema.json` (`semalume.registry`) and `cache-index.schema.json`
  (`semalume.cache-index`).
- `formatting/<id>.smlf` — formatting DSL sources (`semalume_formatting "<id>" { ... }`).
  `json.smlf` uses the token/pair constructs; `markdown.smlf` and `adoc.smlf` use the SML4
  block constructs (`block heading`, `block fence`, `block list`, `block table`,
  `block callout`) for block-document formatting.
- `formatting/corpus/<id>.json` — formatting corpus fixtures (document/range/on-type cases).
- `benchmarks/` — deterministic benchmark inputs (e.g. `json-large.json`).
- `receipts/` — stored receipts: `benchmark-json.json`, `lsp-conformance.json`,
  `smp-conformance.json`, `semantic-lint-conformance.json`.
- `tools/` — inventory/analyzer/golden harness, corpus builder, validators, runtime replay,
  end-to-end Rouge HTML+CSS equivalence comparator, semantic-lint compiler + conformance suite,
  LSP + SMP conformance suites, benchmark harness.

## Compiled packages (build outputs)

`semalume build` (in `semalume-ruby`) compiles DSL sources into:

- `build/artifacts/languages/<id>/<id>.parg.json` — compiled PARG package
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
ruby tools/validate_language.rb --language-dir languages/<id> --vocabulary vocabulary/semalume-vocabulary.json
ruby tools/compile_semantic_lint.rb --source languages/express/express.smll \
  --output ../build/artifacts/languages/express/express.smll.json
ruby tools/semantic_lint_conformance.rb --bin ../semalume-rs/target/release/semalume-rs
ruby tools/replay_runtimes.rb --language <id> --semalume-rs ../semalume-rs/target/release/semalume-rs
ruby tools/validate_render_e2e.rb --themes-dir ../build/artifacts --language <id> \
  --semalume-bin ../semalume-rs/target/release/semalume-rs
ruby tools/lsp_conformance.rb
ruby tools/smp_conformance.rb
ruby tools/format_conformance.rb
ruby tools/benchmark.rb --input benchmarks/json-large.json --iterations 25 --receipt receipts/benchmark-json.json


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

## Data distribution bundle and registry

The data distribution formats (contract v1) are plain canonical-JSON manifests validated by
`schema/*.schema.json`:

- `semalume.bundle` (`semalume.bundle.json`) — self-contained bundle: copies every
  language's `package`/`parg`/`smls` files, themes, formatting packages and `vocabulary.json`,
  lists Refs sorted by `(kind, id)` with file hashes + content-addressed object URLs, and carries
  a canonical manifest checksum and `runtime_compat` range.
- `semalume.collection` — named version constraints (`*`, `^`, `~`, `>= <= > < = !=`
  comma conjunctions, aliases, `include_embedded`).
- `semalume.lock` — pinned resolution of a collection (exact versions, checksums,
  `grammar_checksum`/`source_hash`/`embedded` for languages), sorted by `(kind, id)`.
- `semalume.registry` (`index.json`) — bundles, artifact Refs with URLs + `file_sha256`,
  vocabulary, license aggregation and provenance list.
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

`build_bundle.rb` defaults to `/Users/mulgogi/src/semalume/build/artifacts` for artifacts and
`https://www.semalume.org/data` as the object URL base; all paths/URLs are overridable with
flags. The tarball is deterministic (sorted files, mtime=0, uid/gid=0). The
`.github/workflows/registry.yml` workflow rebuilds artifacts on push to `main` (and via
`workflow_dispatch`), builds `dist/data/bundles/<version>/semalume.bundle.json`,
`dist/data/bundles/<version>.tar.gz` and `dist/data/index.json`, validates them, and uploads
`dist/data` as the `semalume-data` workflow artifact. Local build outputs go to `dist/`
(gitignored).
