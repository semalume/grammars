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
  - `manifest.json` — identity, aliases, filenames, MIME types, service model, provenance
    (Rouge MIT + Pygments BSD-2-Clause notice), DSL source references + source hashes, corpus
    reference
  - `corpus/cases.json` + `corpus/corpus.json` — byte-covering golden token streams with the
    compiled package checksum pins (`grammar_checksum`, `semantics_checksum`)
  - `intentional-differences.json` — documented semantic deviations vs Rouge (when any)
- `vocabulary/semalume-vocabulary.json` — canonical semantic roles + modifiers.
- `schema/` — manifest, semantics package, corpus, formatting schemas.
- `formatting/<id>.smlf` — formatting DSL sources (`semalume_formatting "<id>" { ... }`).
- `benchmarks/` — deterministic benchmark inputs (e.g. `json-large.json`).
- `receipts/` — stored receipts: `benchmark-json.json`, `lsp-conformance.json`,
  `smp-conformance.json`.
- `tools/` — inventory/analyzer/golden harness, corpus builder, validators, runtime replay,
  end-to-end Rouge HTML+CSS equivalence comparator, LSP + SMP conformance suites, benchmark
  harness.

## Compiled packages (build outputs)

`semalume build` (in `semalume-ruby`) compiles DSL sources into:

- `build/artifacts/languages/<id>/<id>.parg.json` — compiled PARG package
- `build/artifacts/languages/<id>/<id>.smls.json` — compiled semantics package
  (`kind: "semalume.semantics"`, pairing the grammar checksum and source hashes)
- `build/artifacts/languages/<id>/<id>.package.json` — language package index for the language
- `build/artifacts/formatting/<id>.smlf.json` — compiled formatting package
  (`kind: "semalume.formatting"`)

Source directories never contain compiled JSON. `semalume build --roots .` rebuilds everything.

## Validation and conformance tools

```sh
ruby tools/validate_language.rb --language-dir languages/<id> --vocabulary vocabulary/semalume-vocabulary.json
ruby tools/replay_runtimes.rb --language <id> --semalume-rs ../semalume-rs/target/release/semalume-rs
ruby tools/validate_render_e2e.rb --themes-dir ../build/artifacts --language <id> \
  --semalume-bin ../semalume-rs/target/release/semalume-rs
ruby tools/lsp_conformance.rb
ruby tools/smp_conformance.rb
ruby tools/benchmark.rb --input benchmarks/json-large.json --iterations 25 --receipt receipts/benchmark-json.json
```

Tools read compiled packages from `../build/artifacts/languages/` (override with `--build-dir`) and
themes from `../build/artifacts/themes/`. `replay_runtimes.rb` computes the embedded-language
dependency closure from the compiled semantics packages and passes it to the Rust, Ruby/Magnus,
Python/PyO3 and TypeScript/wasm runtimes.
