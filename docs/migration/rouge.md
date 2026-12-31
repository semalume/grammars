# Migrating from Rouge grammars

Rouge (pinned at 5.1.0 in this registry) is the Ruby port of Pygments lexers
and themes. Rouge-derived languages carry `provenance.upstream: "rouge"`,
the MIT notice, and the BSD-2-Clause notice for the Pygments material Rouge
adapted (`license: ["MIT", "BSD-2-Clause"]`, `pygments_notice: true`).

## 1. Inventory the lexer

`tools/rouge_inventory.rb` regenerates the Rouge reference inventory from the
installed Rouge gem: lexer metadata rows, theme rows, the token taxonomy and a
pinned provenance record. Record:

| Manifest field | Rouge source |
|---|---|
| `provenance.upstream` | `"rouge"` |
| `provenance.upstream_version` | `"5.1.0"` |
| `provenance.upstream_checksum` | `sha256:` of the pinned Rouge distribution archive |
| `provenance.upstream_class` | e.g. `Rouge::Lexers::JSON` |
| `provenance.upstream_file` | e.g. `lib/rouge/lexers/json.rb` |
| `provenance.upstream_tag` | the Rouge lexer tag consumed by the parity oracles (e.g. `json`) |
| `provenance.license`, `license` | `["MIT", "BSD-2-Clause"]` |
| `provenance.attribution` | `"Port based on Rouge 5.1.0 (MIT); adapted Pygments material under BSD-2-Clause."` |
| `provenance.pygments_notice` | `true` |
| `filenames`, `mimetypes`, `aliases` | from the lexer metadata |

The onboarding gate enforces the licensing obligations: a Rouge upstream must
carry the MIT license and `pygments_notice: true`, and the attribution must
name the upstream version.

## 2. Prepare the lexer metadata JSON

```json
{
  "upstream_version": "5.1.0",
  "upstream_class": "Rouge::Lexers::Foo",
  "upstream_file": "lib/rouge/lexers/foo.rb",
  "upstream_tag": "foo",
  "aliases": ["foo"],
  "filenames": ["*.foo"],
  "mimetypes": ["text/x-foo"]
}
```

`ruby tools/onboard_language.rb --from rouge --input rouge-lexer.json ...`
defaults `upstream` to `"rouge"`, fills the MIT + BSD-2-Clause license set and
`pygments_notice: true`, and generates the attribution sentence when none is
supplied.

## 3. Map Rouge token types to semantic roles

Rouge token types follow the Pygments hierarchy. Map them through the shared
mapping table (`tools/rouge_golden.rb --mapping`) onto the canonical roles in
`vocabulary/semalume-vocabulary.json`:

- `Keyword.*` → `keyword` and sub-roles (`keyword.control`, `keyword.type`,
  `keyword.constant`, `keyword.namespace`)
- `Comment.*` → `comment` / `comment.line` / `comment.block` /
  `comment.documentation`
- `Literal.String.*` → `string` / `string.quoted.*` / `string.escape` /
  `string.regexp`
- `Literal.Number.*` → `number` / `number.float` / `number.integer` / ...
- `Name.*` → `entity.name.*` (`Function`, `Class`, `Builtin`, `Variable`, ...)
- `Operator.*` → `operator` / `operator.word`
- `Punctuation.*` → `punctuation` / `punctuation.delimiter`
- `Error` → `invalid`

Express the lexer regions as PARG rules with captures (`as <capture>`) and
bind the captures in `languages/<id>/<id>.smls`.

## 4. Golden vectors and rendered-style parity

`tools/rouge_golden.rb` captures a reference golden token vector from a pinned
Rouge lexer:

```sh
ruby tools/rouge_golden.rb --lexer <rouge-tag> --input sample.txt \
  --mapping path/to/token-role-mapping.tsv --output golden.json
```

`tools/validate_render_e2e.rb` is the end-to-end Rouge HTML+CSS equivalence
comparator: it renders the corpus through Rouge and through the Semalume
Rust engine + theme pipeline and reports differences. Accepted rendered-style
differences are recorded per language in `languages/<id>/intentional-differences.json`
(documenting case name, theme, difference and reason); a difference that
reveals a semantic misclassification is fixed in the grammar/bindings rather
than waived.

`tools/rouge_analyze.rb` inspects lexer state structure to guide the PARG
port (states, transitions, rule counts).

## 5. Onboard and open the pull request

```sh
ruby tools/onboard_language.rb --language <id> \
  --from rouge --input path/to/rouge-lexer.json \
  --smls path/to/<id>.smls --cases path/to/cases.json \
  --grammar path/to/<id>.parg \
  --root . --write --build-corpus \
  --semalume-ruby ../semalume-ruby \
  --semalume-bin ../semalume-rs/target/release/semalume-rs

ruby tools/onboard_language.rb --language <id> --check --require-receipt
```

Include `intentional-differences.json` when the language has documented
rendered-style deviations. See `docs/contributing.md` and `docs/reviewing.md`
for the full gate and review checklist.
