# Migrating from Pygments grammars

Pygments (pinned at 2.20.0 in this registry) is a Python lexer library. Most
Pygments-derived languages in the registry carry `provenance.upstream:
"pygments"` with the BSD-2-Clause license and `pygments_notice: true`.

## 1. Inventory the lexer

`tools/pygments_inventory.rb` regenerates the Pygments reference inventory
from the installed Pygments package: lexer metadata rows, alias coverage
against the registry, and a pinned provenance record. Use it to find the
lexer's class name, aliases, filenames, MIME types and source file:

```sh
ruby tools/pygments_inventory.rb --help
```

Record these manifest fields from the inventory row:

| Manifest field | Pygments source |
|---|---|
| `provenance.upstream` | `"pygments"` |
| `provenance.upstream_version` | `"2.20.0"` (the pinned release) |
| `provenance.upstream_class` | dotted lexer class, e.g. `pygments.lexers.grammar_notation.AbnfLexer` |
| `provenance.upstream_file` | `pygments/lexers/<module>.py` |
| `provenance.upstream_tag` | the lexer alias used by the parity tool |
| `provenance.upstream_checksum` | `sha256:` of the pinned Pygments archive (optional, recorded when available) |
| `provenance.license`, `license` | `["BSD-2-Clause"]` |
| `provenance.attribution` | `"Port based on Pygments 2.20.0 (BSD-2-Clause)."` (must name upstream and version) |
| `provenance.pygments_notice` | `true` |
| `filenames`, `mimetypes`, `aliases` | from the lexer metadata |

## 2. Prepare the lexer metadata JSON

`tools/onboard_language.rb --from pygments` accepts a small JSON file with the
lexer metadata (the same fields as above) and seeds the manifest provenance
and licensing record:

```json
{
  "upstream_version": "2.20.0",
  "upstream_class": "pygments.lexers.textfmts.FooLexer",
  "upstream_file": "pygments/lexers/textfmts.py",
  "upstream_tag": "foo",
  "upstream_checksum": "sha256:...",
  "aliases": ["foo"],
  "filenames": ["*.foo"],
  "mimetypes": ["text/x-foo"]
}
```

With `--from pygments`, the onboarding tool defaults `upstream` to
`"pygments"`, `license` to `["BSD-2-Clause"]`, `pygments_notice` to `true`,
and generates the attribution sentence when none is supplied.

## 3. Map token types to semantic roles

Pygments token types are mapped onto Semalume roles through the shared
mapping table (`../themes/mapping/pygments-tokens.tsv` for the parity tool;
the canonical vocabulary lives in `vocabulary/semalume-vocabulary.json`).
Rules of thumb:

- `Token.Keyword.*` → `keyword` / `keyword.control` / `keyword.type` /
  `keyword.constant` / `keyword.namespace`
- `Token.Comment.*` → `comment` / `comment.line` / `comment.block` /
  `comment.documentation`
- `Token.String.*` → `string` / `string.quoted.*` / `string.escape` /
  `string.regexp` / `string.documentation`
- `Token.Number.*` → `number` / `number.float` / `number.integer` / `number.hex`
  / `number.octal` / `number.binary`
- `Token.Name.*` → `entity.name`, `entity.name.function`, `entity.name.class`,
  `entity.name.type`, `entity.name.builtin`, `entity.name.variable`, ...
- `Token.Operator.*` → `operator` / `operator.word`
- `Token.Punctuation.*` → `punctuation` / `punctuation.delimiter`
- `Token.Error` → `invalid`
- `Token.Text.Whitespace` → `whitespace` / `text`

When the Pygments lexer uses state machines, express the same regions as PARG
rules and capture the token classes as `as <capture>` terms; bind each capture
to a role in `languages/<id>/<id>.smls`. The `.smls` bindings are validated
against the vocabulary by the onboarding gate.

## 4. Seed the corpus and verify parity

Create `languages/<id>/corpus/cases.json` with valid, edge, recovery, CRLF and
Unicode cases (at least one `valid` case and one malformed/recovery case) and
build the golden corpus (`ruby tools/onboard_language.rb ... --build-corpus`
or `tools/build_corpus.rb`).

`tools/pygments_parity.rb` compares the Semalume token stream against the
pinned Pygments lexer per input byte, using the shared mapping table:

```sh
ruby tools/pygments_parity.rb --language <id> --alias <pygments-alias> \
  --build-dir ../build/artifacts/languages \
  --semalume-bin ../semalume-rs/target/release/semalume-rs \
  --mapping ../themes/mapping/pygments-tokens.tsv
```

Pygments normalizes CRLF/CR to LF before lexing; the parity harness applies
the same normalization so byte offsets align. Token boundaries may differ
between a state-machine lexer and a PARG grammar; the comparator checks the
role assigned to every input byte, not token cuts. Document accepted
semantic differences in `provenance.deviations` and keep the cases in the
corpus so the difference is reviewable.

## 5. Onboard and open the pull request

```sh
ruby tools/onboard_language.rb --language <id> \
  --from pygments --input path/to/lexer.json \
  --smls path/to/<id>.smls --cases path/to/cases.json \
  --grammar path/to/<id>.parg \
  --root . --write --build-corpus \
  --semalume-ruby ../semalume-ruby \
  --semalume-bin ../semalume-rs/target/release/semalume-rs

ruby tools/onboard_language.rb --language <id> --check --require-receipt
```

The pull request must include the manifest, bindings, corpus, onboarding
receipt and refreshed receipts; see `docs/contributing.md` for the checklist
and `docs/reviewing.md` for what reviewers verify.
