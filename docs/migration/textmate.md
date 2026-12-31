# Migrating from TextMate grammars

TextMate grammars (`.tmLanguage`, `.tmLanguage.json`, `.plist`) are regular
expression lists that attach **scope selectors** to matched regions. They are
not a parser and do not expose a lossless syntax tree, so Semalume does not
import them as a grammar. Instead, TextMate scopes are used as a **role oracle**
and taxonomy reference while the language is expressed as PARG + `.smls`.

## 1. Extract and map the scopes

`mapping/ecosystem/textmate-scopes.tsv` maps TextMate scope selectors onto
Semalume vocabulary roles. `tools/ecosystem/textmate_scopes.rb` resolves a
scope list through that table (exact match first, then longest dotted prefix;
descendant selectors use their last component; leading `-` exclusion markers
are stripped) and writes a deterministic `semalume.ecosystem-map` report:

```sh
ruby tools/ecosystem/textmate_scopes.rb \
  --input path/to/scopes.txt --output /tmp/textmate-map.json
```

The fixture `fixtures/ecosystem/textmate/scopes.txt` shows the input format
(one selector per line, `#` comments allowed). Unmapped selectors are
reported in the output so you can decide whether a new vocabulary role is
needed (see `docs/governance.md`) or whether an existing role fits.

## 2. Produce a bindings scaffold

Given a PARG grammar and the scope list, the onboarding tool runs the mapper
and scaffolds `.smls` bindings for the grammar's captures, matching each
capture name against the mapped scope taxonomy (with name-based fallbacks):

```sh
ruby tools/onboard_language.rb --language <id> \
  --from textmate --input path/to/scopes.txt \
  --grammar path/to/<id>.parg \
  --cases path/to/cases.json \
  --root . --dry-run --out /tmp/staged-<id>
```

Review every scaffolded binding: the scaffold is a starting point, not a
reviewed port. Grammar capture names rarely equal TextMate scope names
verbatim, so verify each capture against the grammar and the upstream
`tmLanguage` rules. Replace fallback roles (`text`, `other`) before shipping.

## 3. Grammar source

TextMate regexes are not converted automatically into PARG. Build or obtain a
lossless PARG grammar for the language:

- prefer the canonical `parsanol/grammars` grammar (lite or deep) when one
  exists;
- for an ANTLR4 lexer, translate the lexer with
  `tools/ecosystem/antlr_lexer.rb` (and `--from antlr` in the onboarding tool)
  and treat the generated `.parg`/`.smls` as a scaffold;
- for a hand-written tokenizer grammar, follow the PARG grammar style of
  neighboring languages (`grammar <Name> version "1.0.0" edition 2`, captures
  with `as <capture>`, `entry main: ...`).

Record the **grammar's** provenance (upstream repository/version/license) in
the manifest, not the TextMate bundle's, unless the TextMate grammar is the
actual source being ported — in that case record it as `upstream` and describe
the role reference in `attribution`/`deviations`. Never ship a TextMate
grammar file without its license notice.

## 4. Corpus and validation

Seed `corpus/cases.json` with inputs covering the scopes you mapped (keywords,
comments, strings, numbers, identifiers, operators, punctuation, plus
recovery, CRLF and Unicode cases), build the golden corpus, and run:

```sh
ruby tools/onboard_language.rb --language <id> --check --require-receipt
```

The same gate runs in CI on changed language directories; see
`docs/contributing.md`.
