# dry_run_parser: parser-profile onboarding fixture

A self-contained contribution for the parser-profile language `demo_parser`.
It exercises the static projection provenance chain of the onboarding gate
without requiring an engine extraction:

- `deep.parg` — canonical deep grammar fixture in `parsanol/grammars` style
  (`grammars/demo_parser.parg` in `grammar_source`);
- `demo_parser.parg` — committed derived grammar (in a live contribution this
  is produced by `semalume-rs tailor` and never hand-edited);
- `demo_parser.smls` — bindings for the three captures;
- `cases.json` / `corpus.json` — corpus seeds and golden streams;
- `contribution.json` — parser profile metadata, `grammar_source` pointing at
  the deep grammar, a `projection` block (`deep_grammar_sha256`,
  `bindings_sha256`, `derived_grammar_sha256`, selector/embed counts,
  `report_digest`) and the parser `mapping_entry`.

The hashes and `report_digest` in `contribution.json` are fixture-static: they
are self-consistent so the static `projection` check passes, while the real
`semalume-rs tailor` extraction gate (`tools/tailor_lite_grammar.rb --check`,
CI job `projection-gate`) remains the authority for live languages. When the
onboarding tool is given `--semalume-bin` and a real deep grammar it runs the
extraction check as well.

See `tools/test_onboard_language.rb` for the write/check/drift assertions.
