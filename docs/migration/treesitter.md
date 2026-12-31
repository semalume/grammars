# Migrating from tree-sitter grammars

tree-sitter grammars (`grammar.js` / `grammar.json` with generated parsers) and
their `highlights.scm` queries capture syntax nodes and highlight captures.
Semalume does not embed tree-sitter parsers: the canonical grammar is a PARG
grammar in `parsanol/grammars`, and the highlight captures serve as a **role
taxonomy and oracle** for the `.smls` bindings.

## 1. Map highlight captures to semantic roles

`mapping/ecosystem/treesitter-captures.tsv` maps tree-sitter highlight
captures onto Semalume vocabulary roles. `tools/ecosystem/treesitter_highlights.rb`
reads a `highlights.scm` query, strips `;` comments, extracts every `@capture`
(and top-level `(node ...) @capture` associations), resolves each capture
through the table (exact capture name, then progressively shorter dotted
prefixes), and writes a deterministic `semalume.ecosystem-map` report with
`unmapped_captures`:

```sh
ruby tools/ecosystem/treesitter_highlights.rb \
  --input path/to/highlights.scm --output /tmp/treesitter-map.json
```

The fixture `fixtures/ecosystem/treesitter/highlights.scm` shows the input
format. Review `unmapped_captures`: either map them to an existing vocabulary
role in the `.smls` bindings, or propose a vocabulary addition through the
governance process (`docs/governance.md`).

## 2. Produce a bindings scaffold

```sh
ruby tools/onboard_language.rb --language <id> \
  --from treesitter --input path/to/highlights.scm \
  --grammar path/to/<id>.parg \
  --cases path/to/cases.json \
  --root . --dry-run --out /tmp/staged-<id>
```

The scaffold maps the grammar's `as <capture>` captures onto the mapped
capture roles (exact match first, then name heuristics for common tokens such
as `keyword_control`, `comment_line`, `number_integer`, `string_escaped`).
Captures whose names do not align with the query's captures fall back to
`text`/`other`; review every binding and refine the `.smls` source directly.

## 3. Grammar source and licensing

tree-sitter's generated parser and node structure are not the PARG grammar.
Author or obtain the PARG grammar:

- prefer the canonical grammar in `parsanol/grammars` when one exists;
- reuse tree-sitter node/field names and capture intent when designing
  captures for deep grammars (parser profile) and `.smls` selectors;
- if tree-sitter grammar definitions (often MIT-licensed) are the source you
  adapted, record that upstream, its version and license in the manifest
  `provenance` block and keep its notice; otherwise record the language
  specification/repository that the PARG grammar was ported from.

## 4. Corpus and validation

Seed `corpus/cases.json` from the query's highlighted constructs (valid, edge,
recovery, CRLF and Unicode cases), build the golden corpus with the reference
engine, and run:

```sh
ruby tools/onboard_language.rb --language <id> --check --require-receipt
```

Deep-grammar (parser profile) languages additionally pass the projection gate
`tools/tailor_lite_grammar.rb --check` in CI; see
`docs/contributing.md#parser-profile-languages`.
