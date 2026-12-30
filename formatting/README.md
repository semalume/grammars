# Formatting models

`formatting/<id>.smlf` is the SMLF formatting-model source for one language
(`semalume_formatting "<id>" { ... }`); `semalume build --only formatting`
compiles it to `build/artifacts/formatting/<id>.smlf.json`. The models are
projections over the lossless token stream: they describe whitespace and
line-breaking only, never token text.

## Options and constructs

- `option indent_width`, `line_width`, `line_ending` (`lf`, `crlf`, `auto`),
  `final_newline`, `max_blank_lines` — layout options (schema
  `schema/formatting-model.schema.json`).
- `pair OPEN CLOSE` — balanced delimiter pair used for grouping, range
  formatting and width-driven breaking.
- `separator TOKEN` — token followed by a soft line break (flat: a space).
- `space_after TOKEN` — token rendered with a following space.
- `no_space_before TOKEN` / `no_space_after TOKEN` — context-free spacing
  suppression at token boundaries.
- `on_type_trigger CHAR` — characters that trigger on-type formatting.
- `block heading|fence|list|table|callout` — SML4 block-document constructs
  for line-oriented formats (Markdown, AsciiDoc, Fluent, LML, PARG, SMLS).

The token/pair formatter is context-free: it does not know keyword vs call
parentheses, array indexing vs array literals, or member-access punctuation
that a grammar folds into a single token. Those constructs are listed as
unsupported per model below instead of being guessed.

## Model catalog (33 models)

| Language | Indent | Model kind | Notes / unsupported constructs |
|---|---:|---|---|
| adoc | 2 | block | heading/fence/list/callout; inline markup not reflowed |
| c | 2 | token | pointer declarators and keyword-parentheses use generic spacing |
| cpp | 2 | token | same as C |
| css | 2 | token | selectors whose tokens include `.` are not re-attached |
| csharp | 4 | token | bracket attachment context-free (`int[]` → `int []`); no preprocessor/interpolated-string layout |
| dart | 2 | token | generic type arguments not recognized; newline-delimited statements not modeled |
| go | 2 | token | grammar marks function bodies and `:=` recovered; such inputs stay untouched |
| java | 2 | token | comments and some method-call expressions are unparsed by the grammar; such inputs stay untouched |
| javascript | 2 | token | comments unparsed by the grammar; template literals/ASI not modeled |
| typescript | 2 | token | same limitations as JavaScript |
| json | 2 | token | width-driven group layout; no source line-break preservation |
| python | 4 | token | `\r` is tokenized invalid (CRLF inputs stay untouched); statement layout not modeled |
| ruby | 2 | token | statement layout not modeled; spaced hash labels hit the trailing-whitespace engine defect (`known_issues`) |
| rust | 2 | token | `.field` property tokens are not re-attached to the receiver |
| php | 2 | token | `->` spacing modeled; inheritance/use layout not modeled |
| protobuf | 2 | token | field/enum table alignment not modeled |
| zig | 4 | token | keyword-parentheses use generic spacing |
| solidity | 4 | token | mapping `=>` tokenization depends on the grammar |
| scss | 2 | token | same selector limitation as CSS; at-rule layout is width-driven |
| glsl | 4 | token | preprocessor directives are generic tokens |
| vhdl | 2 | token | case/record alignment not modeled |
| ada | 3 | token | case/record alignment not modeled |
| clojure | 2 | token | special-form indentation not modeled; commas preserved |
| nix | 2 | token | idiomatic attrset/let layout is width-driven |
| apex | 4 | token | annotations and SOQL/SOSL not specially modeled |
| sql | 2 | token | keyword-parenthesis spacing context-free; SELECT-list wrapping not modeled |
| graphql | 2 | token | selection sets width-wrapped without field-per-line indentation |
| fluent | 2 | block | line comments/blank lines normalized; selectors/placeables not reflowed |
| lml | 2 | block | line-oriented class/attribute layout |
| parg | 2 | block | line-oriented grammar-rule layout |
| smls | 2 | block | line-oriented semantics-rule layout |
| markdown | 2 | block | heading/fence/list/table; inline markup not reflowed |
| ladl | 2 | token | generic pair/separator spacing; LADL block layout not modeled |

## Deliberately unmodelled languages

The token/pair formatter does not preserve a single newline between
statements unless a separator token (usually `;`) or a blank line exists.
Languages whose statement boundaries are newline-delimited would be corrupted
by whitespace normalization, so they are intentionally not modelled until the
engine can preserve statement boundaries: Kotlin, Swift, Scala, Groovy, Lua,
Elixir, Haskell, OCaml, F#, Nim, Julia, R, YAML, TOML, INI, Shell, HCL, and
indent-sensitive languages in general. Markup languages whose tag structure is
not a delimiter pair (HTML/XML) are also unmodelled. Adding one of these
requires an engine/schema construct for statement or tag layout, not just a
new `.smlf`.

## Corpus, tags and known issues

`formatting/corpus/<id>.json` (schema `schema/formatting-corpus.schema.json`)
holds document, range and on-type cases. Every corpus must cover the tags
`trivia`, `crlf`, `unicode`, `malformed` and `idempotence`, and must contain at
least one range and one on-type case. `unsupported_constructs` records
explicit model limitations. `known_issues` declares checks that are expected
to fail with a rationale; the conformance gate reports them separately and
fails if a declared known issue starts passing (stale entry).

`formatting/differential/<id>.json` records reference-formatter output
(Prettier, Black, rustfmt, gofmt, clang-format, RuboCop) as a differential
oracle. Differences are allowed only with an `intentional_differences` entry
carrying a category and rationale (for example width-driven vs block-expanding
layout). `conformance/format-parity.json` holds language-independent vectors
run by all four runtimes.

## Gates

```sh
ruby tools/format_conformance.rb --bin ../semalume-rs/target/release/semalume-rs --check
ruby tools/format_differential.rb --bin ../semalume-rs/target/release/semalume-rs --check
ruby tools/format_property.rb --bin ../semalume-rs/target/release/semalume-rs --check
ruby tools/format_parity.rb --semalume-rs ../semalume-rs/target/release/semalume-rs \
  --ruby-root ../semalume-ruby --python-root ../semalume-py --ts-root ../semalume-ts \
  --require-all --check
```

- `format_conformance.rb` — schema/coverage validation plus full/range/on-type
  checks: minimality, first-difference edit start, token/trivia preservation,
  idempotence, edit bounds and known-issue accounting
  (`receipts/format-conformance.json`).
- `format_differential.rb` — re-runs Semalume for every recorded differential
  case, requires documented differences, and optionally re-runs installed
  reference formatters (`--verify-reference`)
  (`receipts/format-differential.json`).
- `format_property.rb` — deterministic seeded whitespace mutations and
  truncations of valid corpus cases check token/trivia preservation, minimal
  edits, idempotence, determinism and malformed-input safety; a >=16KB input
  per language is checked against `benchmarks/format-perf-budgets.json` using
  waited-children CPU time (`receipts/format-property.json`).
- `format_parity.rb` — byte-identical formatted output and edit lists across
  Rust, Ruby, Python and TypeScript for every shared vector
  (`receipts/format-parity.json`).

CI runs the Rust-only gates in `.github/workflows/formatting.yml`; the
cross-runtime parity job builds the Ruby/Python/TypeScript runtimes and runs
`format_parity.rb --require-all --check`.
