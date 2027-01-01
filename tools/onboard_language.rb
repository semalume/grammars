#!/usr/bin/env ruby
# frozen_string_literal: true

# One-command language onboarding flow and conformance gate
# (semalume/grammars#230).
#
# A fresh contributor adds or extends a language by supplying the grammar
# source pin, the `.smls` appearance bindings, the corpus seed cases and the
# provenance/licensing metadata, then running this tool once:
#
#   ruby tools/onboard_language.rb --language <id> --check
#
# `--check` runs the same gates as CI for the language and the registry
# receipts:
#   - layout: manifest, bindings, corpus cases and golden corpus present, and
#     no compiled outputs in the source tree;
#   - manifest schema and contract: artifact paths and source hashes, entries,
#     vocabulary version, capability tier;
#   - provenance and licensing: upstream identity, attribution, license/notice
#     obligations for Rouge (MIT) and Pygments (BSD-2-Clause) material;
#   - grammar_source pin consistency with mapping/parsanol-grammars.json;
#   - parser-profile projection provenance (hash chain, counts, report digest)
#     and a deterministic re-extraction check when a deep grammar and
#     semalume-rs binary are available;
#   - `.smls` bindings: static DSL parse, roles and modifiers against
#     vocabulary/semalume-vocabulary.json, grammar/entry and embed/delegate/
#     literate closure;
#   - corpus: schema, cases.json sync, token-stream coverage and vocabulary
#     compliance, case tags;
#   - the language capability matrix (claims, tiers and committed receipt) via
#     tools/capability_matrix.rb;
#   - the deterministic onboarding receipt receipts/onboarding/<id>.json.
#
# `--write` scaffolds or refreshes a language directory from a template or a
# migration source, synchronizes capability claims and the capability matrix
# receipt, and records the onboarding receipt. `--dry-run` stages the
# contribution in a temporary registry overlay (or --out DIR) and runs the
# full gate there, leaving --root untouched.
#
# Migration sources for --from:
#   template    contribution JSON (+ optional files) or metadata flags
#   fixture     dry-run contribution directory (contribution.json + files)
#   antlr       ANTLR4 lexer grammar (.g4) -> PARG + SMLS scaffold
#   textmate    TextMate scope list -> role map + bindings scaffold
#   treesitter  tree-sitter highlights.scm -> role map + bindings scaffold
#   prism       Prism token list -> role map + bindings scaffold
#   lezer       Lezer highlight tags -> role map + bindings scaffold
#   pygments    Pygments lexer metadata JSON -> manifest provenance/license
#   rouge       Rouge lexer metadata JSON -> manifest provenance/license
#
# `--from antlr|textmate|treesitter|prism|lezer|pygments|rouge` scaffolds the
# bindings from the grammar's captures (`--grammar FILE`) or takes explicit
# bindings (`--smls FILE`); see docs/contributing.md and docs/migration/.
#
# Usage:
#   ruby tools/onboard_language.rb --language ID --check [--root DIR]
#   ruby tools/onboard_language.rb --language ID --from SOURCE [--input PATH] --write
#   ruby tools/onboard_language.rb --language ID --from fixture --input DIR --dry-run --out DIR
#   ruby tools/onboard_language.rb --language ID --write      # refresh receipts
#   ruby tools/onboard_language.rb --all --check

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "tmpdir"

require_relative "lib/canonical_json"
require_relative "lib/data_support"
require_relative "lib/language_closure"
require_relative "lib/parsanol_grammars"
require_relative "capability_matrix"
require_relative "validate_corpora"
require_relative "build_corpus"
require_relative "tailor_lite_grammar"
require_relative "ecosystem/lib/ecosystem"
require_relative "ecosystem/antlr_lexer"
require_relative "ecosystem/textmate_scopes"
require_relative "ecosystem/prism_lezer"
require_relative "ecosystem/treesitter_highlights"

module Onboarding
  ROOT = File.expand_path("..", __dir__)
  TOOL = "grammars/tools/onboard_language.rb"
  RECEIPT_DIR = "receipts/onboarding"
  MATRIX_RECEIPT = "receipts/language-capability-matrix.json"
  MAPPING_PATH = "mapping/parsanol-grammars.json"
  VOCABULARY_PATH = "vocabulary/semalume-vocabulary.json"
  CONTRIBUTION_KIND = "semalume.onboarding-contribution"
  RECEIPT_KIND = "semalume.onboarding-receipt"
  SOURCES = %w[template fixture antlr textmate treesitter prism lezer pygments rouge].freeze
  TIERS = %w[tokenizer parser lint semantic].freeze
  COMPILED_EXTENSIONS = %w[.parg.json .smls.json .smll.json .smlf.json .package.json .parg.meta.json].freeze
  COMPILED_NAMES = %w[smlc smlt smla].freeze
  ENGINE_CHECKS = %w[projection-extraction corpus-token-replay].freeze

  SMLS_HEADER = /\Asemalume_semantics\s+"([^"]+)"\s+language\s+([a-z][a-z0-9_]*)\s*\{\s*\z/
  SMLS_GRAMMAR = /\Agrammar\s+"([^"]+)"\s+entry\s+"([^"]+)"\s*\z/
  SMLS_BINDING = /\A(rule|path)\s+([A-Za-z_][\w.]*)\s*->\s*scope\s+([A-Za-z_][\w.]*)(.*)\z/
  SMLS_EMBED = /\Aembed\s+([A-Za-z_][\w.]*)\s+with\s+grammar\s+"([^"]+)"\s+entry\s+"([^"]+)"(?:\s+max_depth\s+(\d+))?\s*\z/
  SMLS_DELEGATE = /\Adelegate\s+root\s+"([^"]+)"\s+entry\s+"([^"]+)"\s+language\s+"([^"]+)"\s+entry\s+"([^"]+)"(?:\s+needle\s+"([^"]+)")?\s*\z/
  SMLS_LITERATE = /\Aliterate\s+base\s+"([^"]+)"\s+entry\s+"([^"]+)"\s+tex\s+"([^"]+)"\s+entry\s+"([^"]+)"(?:\s+style\s+"([^"]+)")?\s*\z/
  SMLS_MODIFIER_TAIL = /\A(?:\s+modifier\s+[A-Za-z_][\w,]*)*\s*\z/
  LITERATE_STYLES = %w[auto bird latex].freeze
  GRAMMAR_REF = %r{\A\.\./([a-z][a-z0-9_]*)/[a-z][a-z0-9_]*\.parg\z}
  SHA256 = /\Asha256:[0-9a-f]{64}\z/
  DATE = /\A\d{4}-\d{2}-\d{2}\z/
  TAG = /\A[a-z][a-z0-9-]*\z/
  ID = /\A[a-z][a-z0-9_]*\z/

  module_function

  # ------------------------------------------------------------------
  # Basic helpers
  # ------------------------------------------------------------------

  def sha256_text(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def sha256_file(path)
    "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
  end

  def render(object)
    JSON.pretty_generate(object) + "\n"
  end

  def write_json(path, object)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, render(object))
    path
  end

  def language_dir(root, id)
    File.join(root, "languages", id)
  end

  def language_ids(root)
    languages = File.join(root, "languages")
    return [] unless File.directory?(languages)

    Dir.children(languages).sort.select do |id|
      File.file?(File.join(languages, id, "manifest.json"))
    end
  end

  def load_vocabulary(root)
    path = File.join(root, VOCABULARY_PATH)
    raise "vocabulary not found: #{VOCABULARY_PATH}" unless File.file?(path)

    data = JSON.parse(File.read(path))
    {
      "version" => data["version"],
      "roles" => Array(data["roles"]).map { |role| role.is_a?(Hash) ? role["name"] : role },
      "modifiers" => Array(data["modifiers"]).map { |modifier| modifier.is_a?(Hash) ? modifier["name"] : modifier }
    }
  end

  def load_mapping(root)
    path = File.join(root, MAPPING_PATH)
    raise "mapping not found: #{MAPPING_PATH}" unless File.file?(path)

    JSON.parse(File.read(path))
  end

  def split_list(value)
    Array(value).flat_map { |item| item.to_s.split(",") }.map(&:strip).reject(&:empty?)
  end

  def normalized_licenses(value)
    Array(value).map(&:to_s).reject(&:empty?).uniq.sort
  end

  # ------------------------------------------------------------------
  # Static .smls parser (mirrors the semalume-ruby semantics DSL grammar;
  # keeps the onboarding gate independent of the compiler gem)
  # ------------------------------------------------------------------

  def strip_smls_comments(text)
    text.each_line.map do |line|
      out = +""
      in_string = false
      escaped = false
      line.each_char do |character|
        if in_string
          out << character
          if escaped
            escaped = false
          elsif character == "\\"
            escaped = true
          elsif character == '"'
            in_string = false
          end
        elsif character == '"'
          in_string = true
          out << character
        elsif character == "#"
          break
        else
          out << character
        end
      end
      out.rstrip + "\n"
    end.join
  end

  def parse_smls(text)
    errors = []
    parsed = {
      "version" => nil, "language" => nil, "grammar_file" => nil, "grammar_entry" => nil,
      "bindings" => [], "embeds" => [], "delegate" => nil, "literate" => nil
    }
    lines = strip_smls_comments(text).each_line.to_a
    state = :header
    lines.each_with_index do |raw, index|
      line_number = index + 1
      line = raw.strip
      next if line.empty?

      case state
      when :header
        match = SMLS_HEADER.match(line)
        if match
          parsed["version"] = match[1]
          parsed["language"] = match[2]
          state = :body
        else
          errors << "line #{line_number}: expected `semalume_semantics \"1.0\" language <id> {`"
          return [parsed, errors]
        end
      when :body
        if line == "}"
          state = :done
        elsif line == "{"
          errors << "line #{line_number}: brace groups are not allowed inside the body"
        elsif (match = SMLS_GRAMMAR.match(line))
          if parsed["grammar_file"]
            errors << "line #{line_number}: duplicate grammar declaration"
          else
            parsed["grammar_file"] = match[1]
            parsed["grammar_entry"] = match[2]
          end
        elsif (match = SMLS_BINDING.match(line))
          kind, selector, role, tail = match[1], match[2], match[3], match[4].to_s
          unless SMLS_MODIFIER_TAIL.match?(tail)
            errors << "line #{line_number}: malformed binding modifier clause #{tail.inspect}"
            next
          end
          modifiers = tail.scan(/\bmodifier\s+([A-Za-z_][\w,]*)/).flatten.flat_map { |names| names.split(",") }.reject(&:empty?)
          parsed["bindings"] << {
            "kind" => kind, "selector" => selector, "role" => role,
            "modifiers" => modifiers, "line" => line_number
          }
        elsif (match = SMLS_EMBED.match(line))
          parsed["embeds"] << {
            "selector" => match[1], "grammar_file" => match[2], "entry" => match[3],
            "max_depth" => match[4] ? match[4].to_i : 4, "line" => line_number
          }
        elsif (match = SMLS_DELEGATE.match(line))
          if parsed["delegate"] || parsed["literate"]
            errors << "line #{line_number}: only one delegate/literate declaration is allowed per file"
          else
            parsed["delegate"] = {
              "root" => match[1], "root_entry" => match[2], "language" => match[3],
              "language_entry" => match[4], "needle" => match[5] || "other", "line" => line_number
            }
          end
        elsif (match = SMLS_LITERATE.match(line))
          if parsed["delegate"] || parsed["literate"]
            errors << "line #{line_number}: only one delegate/literate declaration is allowed per file"
          else
            style = match[5] || "auto"
            errors << "line #{line_number}: unknown literate style #{style.inspect}" unless LITERATE_STYLES.include?(style)
            parsed["literate"] = {
              "base" => match[1], "base_entry" => match[2], "tex" => match[3],
              "tex_entry" => match[4], "style" => style, "line" => line_number
            }
          end
        else
          errors << "line #{line_number}: unrecognized statement: #{line}"
        end
      when :done
        errors << "line #{line_number}: content after the closing brace"
      end
    end

    if state == :header
      errors << "source is empty or lacks a header"
    elsif state == :body
      errors << "missing closing brace"
    end
    errors << "a grammar declaration is required" if parsed["grammar_file"].nil? && state != :header
    if parsed["version"] && parsed["version"] != "1.0"
      errors << "unsupported semalume source version #{parsed['version'].inspect}; expected \"1.0\""
    end
    [parsed, errors]
  end

  # Capture names exposed by a PARG grammar: every `... as <capture>` term.
  def parg_captures(text)
    strip_parg_comments(text).scan(/\bas\s+([A-Za-z_][A-Za-z0-9_]*)/).flatten.uniq
  end

  def strip_parg_comments(text)
    text.each_line.map do |line|
      out = +""
      in_string = false
      escaped = false
      line.each_char do |character|
        if in_string
          out << character
          if escaped
            escaped = false
          elsif character == "\\"
            escaped = true
          elsif character == '"'
            in_string = false
          end
        elsif character == '"'
          in_string = true
          out << character
        elsif character == "#"
          break
        else
          out << character
        end
      end
      out + "\n"
    end.join
  end

  # ------------------------------------------------------------------
  # Role suggestion for migration scaffolds
  # ------------------------------------------------------------------

  ROLE_HINTS = [
    [/whitespace|\bws\b|spacing|newline/, "whitespace"],
    [/comment.*doc|\bdoc.*comment|documentation/, "comment.documentation"],
    [/hashbang|shebang/, "comment.hashbang"],
    [/preproc|preprocessor/, "comment.preprocessor"],
    [/comment/, "comment"],
    [/string.*(doc|documentation)/, "string.documentation"],
    [/string.*escape|\bescape/, "string.escape"],
    [/string.*interp|interpolation/, "string.interpolation"],
    [/regex/, "string.regexp"],
    [/heredoc/, "string.heredoc"],
    [/string.*single/, "string.quoted.single"],
    [/string.*double/, "string.quoted.double"],
    [/string.*backtick/, "string.quoted.backtick"],
    [/string.*delimiter|string.*quote|\bquote\b/, "string.delimiter"],
    [/string.*char|\bchar\b/, "string.char"],
    [/string|\bstr\b/, "string"],
    [/keyword.*(control|kw.control)|\b(if|else|elif|for|while|return|break|continue|switch|case|do|try|catch|throw|yield|await|in|of|match|when|then|unless|until|loop|assert)\b/, "keyword.control"],
    [/keyword.*type|\b(kw.type|struct|enum|interface|trait)\b/, "keyword.type"],
    [/keyword.*(namespace|import|package|module|using|export|from)/, "keyword.namespace"],
    [/keyword.*(const|constant)|\b(true|false|null|nil|none|boolean|bool)\b/, "keyword.constant"],
    [/keyword.*declaration|\b(let|var|mut|const|fn|func|def|function|class)\b/, "keyword.declaration"],
    [/keyword.*pseudo|\bpseudo\b/, "keyword.pseudo"],
    [/keyword.*reserved|\breserved\b/, "keyword.reserved"],
    [/keyword|\bkw\b/, "keyword"],
    [/operator.*word/, "operator.word"],
    [/operator|\bop\b|arithmetic|assignment|\bplus\b|\bminus\b/, "operator"],
    [/punctuation.*indicator/, "punctuation.indicator"],
    [/punctuation.*delimiter|delimiter|\bbracket\b|\bparen\b|\bbrace\b|\bcomma\b|\bcolon\b|\bsemi\b/, "punctuation.delimiter"],
    [/punctuation|\bpunct\b/, "punctuation"],
    [/number.*float|\bfloat\b|\breal\b/, "number.float"],
    [/number.*hex|\bhex\b/, "number.hex"],
    [/number.*oct|\boct(al)?\b/, "number.octal"],
    [/number.*bin|\bbin(ary)?\b/, "number.binary"],
    [/\b(number|numeric|num|int|integer|digit|digits)\b/, "number.integer"],
    [/literal.*date|\bdate\b/, "literal.date"],
    [/literal|\bconstant\b/, "literal"],
    [/function.*magic/, "entity.name.function.magic"],
    [/(function|func|call|method|proc)\b/, "entity.name.function"],
    [/class\b/, "entity.name.class"],
    [/namespace|\bmodule\b|\bpackage\b/, "entity.name.namespace"],
    [/type\b|\btypename\b/, "entity.name.type"],
    [/tag\b|\btagname\b/, "entity.name.tag"],
    [/attribute|\battr\b/, "entity.name.attribute"],
    [/property|\bprop\b|\bfield\b/, "entity.name.property"],
    [/decorator|annotation/, "entity.name.decorator"],
    [/label/, "entity.name.label"],
    [/builtin.*pseudo|\bself\b/, "entity.name.builtin.pseudo"],
    [/builtin|\bstd\b/, "entity.name.builtin"],
    [/exception|\berror\b/, "entity.name.exception"],
    [/variable.*global/, "entity.name.variable.global"],
    [/variable.*instance/, "entity.name.variable.instance"],
    [/variable.*class/, "entity.name.variable.class"],
    [/variable|\bvar\b|\bparam(eter)?\b/, "entity.name.variable"],
    [/identifier|\bident\b|\bname\b|\bsymbol\b/, "entity.name"],
    [/invalid|illegal|bogus|error/, "invalid"],
    [/text|plain/, "text"],
    [/other/, "other"]
  ].freeze

  def suggest_role(capture, role_map, vocabulary_roles)
    name = capture.to_s.downcase.sub(/\A@/, "")
    dotted = name.gsub(/[_-]/, ".")
    exact = role_map[dotted] || role_map[name]
    return exact if exact && vocabulary_roles.include?(exact)

    ROLE_HINTS.each do |pattern, role|
      next unless pattern.match?(dotted)

      return role if vocabulary_roles.include?(role)
    end
    prefixed = lookup_role_map(role_map, dotted) || lookup_role_map(role_map, name)
    return prefixed if prefixed && vocabulary_roles.include?(prefixed)

    "text"
  end

  def lookup_role_map(role_map, candidate)
    return role_map[candidate] if role_map.key?(candidate)

    parts = candidate.split(".")
    (parts.length - 1).downto(1) do |length|
      entry = role_map[parts[0, length].join(".")]
      return entry if entry
    end
    nil
  end

  def scaffold_smls(id, grammar_file, entry, captures, role_map, vocabulary_roles)
    lines = [
      "# Appearance bindings scaffolded by tools/onboard_language.rb — review every",
      "# role against the grammar captures and vocabulary/semalume-vocabulary.json.",
      "semalume_semantics \"1.0\" language #{id} {",
      "  grammar \"#{grammar_file}\" entry \"#{entry}\""
    ]
    captures.each do |capture|
      lines << "  rule #{capture} -> scope #{suggest_role(capture, role_map, vocabulary_roles)}"
    end
    lines << "}"
    "#{lines.join("\n")}\n"
  end

  # ------------------------------------------------------------------
  # Static language checks
  # ------------------------------------------------------------------

  def check_layout(root, id)
    dir = language_dir(root, id)
    errors = []
    errors << "missing language directory languages/#{id}" unless File.directory?(dir)
    return errors unless File.directory?(dir)

    [
      ["manifest.json", "manifest.json"],
      ["#{id}.smls", "bindings #{id}.smls"],
      ["corpus/cases.json", "corpus/cases.json"],
      ["corpus/corpus.json", "corpus/corpus.json"]
    ].each do |relative, label|
      errors << "missing #{label} (languages/#{id}/#{relative})" unless File.file?(File.join(dir, relative))
    end
    Dir.children(dir).sort.each do |name|
      path = File.join(dir, name)
      next unless File.file?(path)

      if COMPILED_EXTENSIONS.any? { |ext| name.end_with?(ext) } || COMPILED_NAMES.include?(File.extname(name).delete_prefix("."))
        errors << "compiled output in source tree: languages/#{id}/#{name}"
      end
    end
    errors
  end

  def check_manifest_schema(manifest, schema_dir)
    schema = File.join(schema_dir, "language-manifest.schema.json")
    Semalume::DataSupport.schema_errors(manifest, schema)
  end

  def check_manifest_contract(root, id, manifest, vocabulary)
    dir = language_dir(root, id)
    errors = []
    errors << "manifest id #{manifest['id'].inspect} does not match directory #{id.inspect}" unless manifest["id"] == id
    errors << "manifest title missing" if manifest["title"].to_s.empty?
    errors << "manifest description missing" if manifest["description"].to_s.empty?
    errors << "manifest version invalid" unless manifest["version"].to_s.match?(/\A\d+\.\d+\.\d+\z/)

    entries = Array(manifest["entries"])
    errors << "manifest entries missing" if entries.empty?
    entries.each do |entry|
      next if entry.is_a?(Hash) && !entry["name"].to_s.empty? && !entry["grammar_entry"].to_s.empty?

      errors << "manifest entry missing name/grammar_entry: #{entry.inspect}"
    end
    default_entry = manifest["default_entry"].to_s
    unless entries.any? { |entry| entry["name"] == default_entry || entry["grammar_entry"] == default_entry }
      errors << "manifest default_entry #{default_entry.inspect} is not one of the entries"
    end

    artifacts = manifest["artifacts"]
    errors << "manifest artifacts missing" unless artifacts.is_a?(Hash)
    grammar_path = manifest.dig("artifacts", "grammar", "path").to_s
    semantics_path = manifest.dig("artifacts", "semantics", "path").to_s
    errors << "artifacts.grammar.path must be #{id}.parg, got #{grammar_path.inspect}" unless grammar_path == "#{id}.parg"
    errors << "artifacts.semantics.path must be #{id}.smls, got #{semantics_path.inspect}" unless semantics_path == "#{id}.smls"

    grammar_profile = manifest.dig("grammar_source", "profile").to_s
    { "grammar" => grammar_path, "semantics" => semantics_path }.each do |kind, relative|
      reference = manifest.dig("artifacts", kind)
      next unless reference.is_a?(Hash)

      declared = reference["source_hash"].to_s
      errors << "artifacts.#{kind}.source_hash missing or malformed" unless SHA256.match?(declared)
      path = File.join(dir, relative)
      next unless File.file?(path)

      actual = sha256_file(path)
      next if declared == actual

      if kind == "grammar" && grammar_profile == "tokenizer"
        # The materialized tokenizer grammar is a build-time copy: when present
        # it must match the pinned source hash; a clean checkout without it is
        # valid.
        errors << "materialized grammar hash mismatch: manifest #{declared} vs #{actual}" unless declared == manifest.dig("grammar_source", "sha256").to_s
      else
        errors << "artifacts.#{kind}.source_hash mismatch: manifest #{declared} vs actual #{actual}"
      end
    end

    if manifest.dig("artifacts", "semantic_lint")
      lint_ref = manifest.dig("artifacts", "semantic_lint")
      errors << "artifacts.semantic_lint.path must be #{id}.smll" unless lint_ref["path"] == "#{id}.smll"
      lint_path = File.join(dir, "#{id}.smll")
      if File.file?(lint_path)
        actual = sha256_file(lint_path)
        errors << "artifacts.semantic_lint.source_hash mismatch: manifest #{lint_ref['source_hash']} vs actual #{actual}" unless lint_ref["source_hash"] == actual
      else
        errors << "artifacts.semantic_lint lists #{id}.smll but the file is missing"
      end
    end

    if manifest.dig("artifacts", "semantic_overlay")
      overlay_ref = manifest.dig("artifacts", "semantic_overlay")
      errors << "artifacts.semantic_overlay.path must be #{id}.smlo" unless overlay_ref["path"] == "#{id}.smlo"
      overlay_path = File.join(dir, "#{id}.smlo")
      if File.file?(overlay_path)
        actual = sha256_file(overlay_path)
        errors << "artifacts.semantic_overlay.source_hash mismatch: manifest #{overlay_ref['source_hash']} vs actual #{actual}" unless overlay_ref["source_hash"] == actual
      else
        errors << "artifacts.semantic_overlay lists #{id}.smlo but the file is missing"
      end
    end

    vocabulary_version = manifest["vocabulary_version"].to_s
    errors << "manifest vocabulary_version #{vocabulary_version.inspect} != vocabulary #{vocabulary['version'].inspect}" unless vocabulary_version == vocabulary["version"].to_s
    tier = manifest["capability_tier"].to_s
    errors << "manifest capability_tier #{tier.inspect} is not a valid tier" unless TIERS.include?(tier)
    corpus = manifest["corpus"].to_s
    if corpus.empty? || corpus.start_with?("/") || corpus.split("/").include?("..")
      errors << "manifest corpus path must be a relative path inside the language directory"
    end
    errors
  end

  def check_provenance(manifest)
    provenance = manifest["provenance"]
    errors = []
    return ["manifest provenance missing"] unless provenance.is_a?(Hash)

    upstream = provenance["upstream"].to_s
    version = provenance["upstream_version"].to_s
    attribution = provenance["attribution"].to_s
    errors << "provenance.upstream missing" if upstream.empty?
    errors << "provenance.upstream_version missing" if version.empty?
    errors << "provenance.upstream_class missing" if provenance["upstream_class"].to_s.empty?
    errors << "provenance.attribution missing" if attribution.empty?
    errors << "provenance.ported_by missing" if provenance["ported_by"].to_s.empty?
    errors << "provenance.ported_at must be YYYY-MM-DD, got #{provenance['ported_at'].inspect}" unless DATE.match?(provenance["ported_at"].to_s)
    errors << "provenance.deviations must be an array" unless provenance["deviations"].is_a?(Array)
    errors << "provenance.pygments_notice must be a boolean" unless [true, false].include?(provenance["pygments_notice"])
    if provenance["upstream_checksum"] && !SHA256.match?(provenance["upstream_checksum"].to_s)
      errors << "provenance.upstream_checksum must be sha256:<64 hex>, got #{provenance['upstream_checksum'].inspect}"
    end

    manifest_license = normalized_licenses(manifest["license"])
    provenance_license = normalized_licenses(provenance["license"])
    errors << "manifest license missing" if manifest_license.empty?
    errors << "provenance.license missing" if provenance_license.empty?
    errors << "manifest license #{manifest_license.inspect} does not match provenance license #{provenance_license.inspect}" unless manifest_license == provenance_license

    unless upstream.empty?
      errors << "provenance.attribution must name the upstream #{upstream.inspect}" unless attribution.downcase.include?(upstream.downcase)
    end
    if upstream.downcase.include?("rouge")
      errors << "Rouge provenance must carry the MIT license notice" unless manifest_license.include?("MIT")
      errors << "Rouge provenance must record pygments_notice=true (Rouge adapted Pygments material)" unless provenance["pygments_notice"] == true
      errors << "Rouge attribution must name the upstream version #{version.inspect}" unless version.empty? || attribution.include?(version)
    elsif upstream.downcase.include?("pygments")
      errors << "Pygments provenance must carry the BSD-2-Clause license notice" unless manifest_license.include?("BSD-2-Clause")
      errors << "Pygments provenance must record pygments_notice=true" unless provenance["pygments_notice"] == true
      errors << "Pygments attribution must name the upstream version #{version.inspect}" unless version.empty? || attribution.include?(version)
    end
    errors
  end

  def check_grammar_source(root, id, manifest, mapping)
    errors = []
    grammar_source = manifest["grammar_source"]
    return ["manifest grammar_source missing"] unless grammar_source.is_a?(Hash)

    errors << "grammar_source.repository must be parsanol/grammars" unless grammar_source["repository"] == "parsanol/grammars"
    errors << "grammar_source.branch missing" if grammar_source["branch"].to_s.empty?
    errors << "grammar_source.commit must be a 40-char sha" unless grammar_source["commit"].to_s.match?(/\A[0-9a-f]{40}\z/)
    profile = grammar_source["profile"].to_s
    errors << "grammar_source.profile must be tokenizer or parser, got #{profile.inspect}" unless %w[tokenizer parser].include?(profile)
    errors << "grammar_source.path missing" if grammar_source["path"].to_s.empty?
    errors << "grammar_source.sha256 malformed" unless SHA256.match?(grammar_source["sha256"].to_s)

    entry = mapping["languages"].is_a?(Hash) ? mapping["languages"][id] : nil
    if entry.nil?
      errors << "language is not listed in #{MAPPING_PATH} (run ruby tools/parsanol_sync.rb --write-mapping)"
      return errors
    end
    source = mapping["source"] || {}
    errors << "mapping source.commit differs from grammar_source.commit" unless grammar_source["commit"] == source["commit"]
    errors << "mapping source.branch differs from grammar_source.branch" unless grammar_source["branch"] == source["branch"]
    expected = profile == "parser" ? entry["deep"] : entry["tokenizer"]
    if expected.nil?
      errors << "mapping has no #{profile} grammar source for #{id}"
    else
      errors << "mapping active profile is #{entry['active'].inspect}, manifest profile is #{profile.inspect}" unless entry["active"] == profile
      %w[repository path sha256].each do |field|
        next if grammar_source[field] == expected[field]

        errors << "grammar_source.#{field} #{grammar_source[field].inspect} != mapping #{expected[field].inspect}"
      end
    end

    materialized = File.join(language_dir(root, id), "#{id}.parg")
    if profile == "tokenizer" && File.file?(materialized) && SHA256.match?(grammar_source["sha256"].to_s)
      actual = sha256_file(materialized)
      errors << "materialized #{id}.parg hash #{actual} != grammar_source.sha256 #{grammar_source['sha256']}" unless actual == grammar_source["sha256"]
    end
    errors
  end

  def check_projection(root, id, manifest, parsed_smls)
    profile = manifest.dig("grammar_source", "profile").to_s
    errors = []
    if profile != "parser"
      errors << "tokenizer profile must not carry a projection block" if manifest.key?("projection")
      return errors
    end

    projection = manifest["projection"]
    return ["parser profile missing manifest projection block"] unless projection.is_a?(Hash)

    grammar_source_sha = manifest.dig("grammar_source", "sha256").to_s
    bindings_sha = manifest.dig("artifacts", "semantics", "source_hash").to_s
    derived_sha = manifest.dig("artifacts", "grammar", "source_hash").to_s
    errors << "projection.tool must be semalume-rs tailor" if projection.key?("tool") && projection["tool"] != "semalume-rs tailor"
    errors << "projection.deep_grammar_sha256 != grammar_source.sha256" unless projection["deep_grammar_sha256"] == grammar_source_sha
    errors << "projection.bindings_sha256 != artifacts.semantics.source_hash" unless projection["bindings_sha256"] == bindings_sha
    errors << "projection.derived_grammar_sha256 != artifacts.grammar.source_hash" unless projection["derived_grammar_sha256"] == derived_sha
    errors << "projection.selector_count must be >= 1" unless projection["selector_count"].is_a?(Integer) && projection["selector_count"].positive?
    unless projection["embed_count"].is_a?(Integer) && projection["embed_count"] >= 0
      errors << "projection.embed_count must be a non-negative integer"
    end
    errors << "projection.report_digest malformed" unless SHA256.match?(projection["report_digest"].to_s)
    if parsed_smls && projection["embed_count"].is_a?(Integer) && projection["embed_count"] != parsed_smls["embeds"].length
      errors << "projection.embed_count #{projection['embed_count']} != #{parsed_smls['embeds'].length} embed declarations in #{id}.smls"
    end
    derived_path = File.join(language_dir(root, id), "#{id}.parg")
    if File.file?(derived_path)
      actual = sha256_file(derived_path)
      errors << "derived grammar hash mismatch: projection #{projection['derived_grammar_sha256']} vs #{actual}" unless actual == projection["derived_grammar_sha256"]
    else
      errors << "missing committed derived grammar languages/#{id}/#{id}.parg"
    end
    errors
  end

  def resolve_grammar_ref(path)
    match = GRAMMAR_REF.match(path.to_s)
    match && match[1]
  end

  def check_bindings(root, id, manifest, parsed_smls, parse_errors, vocabulary)
    errors = parse_errors.dup
    return errors if parsed_smls["language"].nil?

    errors << "bindings language #{parsed_smls['language'].inspect} != #{id.inspect}" unless parsed_smls["language"] == id
    grammar_file = manifest.dig("artifacts", "grammar", "path").to_s
    errors << "bindings grammar #{parsed_smls['grammar_file'].inspect} != #{grammar_file.inspect}" unless parsed_smls["grammar_file"] == grammar_file
    entries = Array(manifest["entries"]).map { |entry| entry["grammar_entry"] }
    unless entries.include?(parsed_smls["grammar_entry"])
      errors << "bindings entry #{parsed_smls['grammar_entry'].inspect} is not a manifest grammar entry (#{entries.inspect})"
    end

    roles = vocabulary["roles"]
    modifiers = vocabulary["modifiers"]
    parsed_smls["bindings"].each do |binding|
      errors << "line #{binding['line']}: unknown semantic role #{binding['role'].inspect} (add it to the vocabulary or fix the binding)" unless roles.include?(binding["role"])
      binding["modifiers"].each do |modifier|
        errors << "line #{binding['line']}: unknown modifier #{modifier.inspect}" unless modifiers.include?(modifier)
      end
    end

    embeds = parsed_smls["embeds"]
    delegate = parsed_smls["delegate"]
    literate = parsed_smls["literate"]
    if parsed_smls["bindings"].empty? && embeds.empty? && delegate.nil? && literate.nil?
      errors << "bindings declare no rule/path/embed/delegate/literate entries"
    end

    embeds.each do |embed|
      target = resolve_grammar_ref(embed["grammar_file"])
      if target.nil?
        errors << "line #{embed['line']}: embed grammar #{embed['grammar_file'].inspect} must reference ../<id>/<id>.parg"
        next
      end
      next if File.file?(File.join(language_dir(root, target), "#{target}.smls"))

      errors << "line #{embed['line']}: embed target languages/#{target}/#{target}.smls is missing"
    end
    if delegate
      [delegate["root"], delegate["language"]].each do |ref|
        target = resolve_grammar_ref(ref)
        if target.nil?
          errors << "line #{delegate['line']}: delegate grammar #{ref.inspect} must reference ../<id>/<id>.parg"
        elsif !File.file?(File.join(language_dir(root, target), "#{target}.smls"))
          errors << "line #{delegate['line']}: delegate target languages/#{target}/#{target}.smls is missing"
        end
      end
    end
    if literate
      [literate["base"], literate["tex"]].each do |ref|
        target = resolve_grammar_ref(ref)
        if target.nil?
          errors << "line #{literate['line']}: literate grammar #{ref.inspect} must reference ../<id>/<id>.parg"
        elsif !File.file?(File.join(language_dir(root, target), "#{target}.smls"))
          errors << "line #{literate['line']}: literate target languages/#{target}/#{target}.smls is missing"
        end
      end
    end
    errors
  end

  def check_corpus(root, id, manifest, vocabulary)
    dir = language_dir(root, id)
    corpus_rel = manifest["corpus"].to_s
    corpus_rel = "corpus/corpus.json" if corpus_rel.empty?
    corpus_path = File.join(dir, corpus_rel)
    errors = []
    return [["missing corpus file languages/#{id}/#{corpus_rel}"], "missing"] unless File.file?(corpus_path)

    corpus = JSON.parse(File.read(corpus_path))
    schema = File.join(root, "schema", "corpus.schema.json")
    errors.concat(Semalume::DataSupport.schema_errors(corpus, schema).map { |error| "corpus schema: #{error}" })
    errors << "corpus kind mismatch" unless corpus["kind"] == "semalume.corpus"
    errors << "corpus schema_version mismatch" unless corpus["schema_version"] == "1.0.0"
    errors << "corpus language #{corpus['language'].inspect} != #{id.inspect}" unless corpus["language"] == id

    cases = Array(corpus["cases"])
    errors << "corpus has no cases" if cases.empty?
    roles = vocabulary["roles"]
    modifiers = vocabulary["modifiers"]
    names = {}
    cases.each do |test_case|
      name = test_case["name"].to_s
      errors << "corpus case missing name" if name.empty?
      errors << "corpus case #{name}: duplicate case name" if names[name]
      names[name] = true
      input = test_case["input"].to_s
      tags = test_case["tags"]
      errors << "corpus case #{name}: tags must be an array of lowercase kebab-case tags" unless tags.is_a?(Array) && tags.all? { |tag| TAG.match?(tag.to_s) }
      ValidateCorpora.token_stream_errors(test_case).each { |error| errors << "corpus: #{error}" }
      Array(test_case["tokens"]).each do |token|
        errors << "corpus case #{name}: unknown semantic role #{token['role'].inspect}" unless roles.include?(token["role"])
        Array(token["modifiers"]).each do |modifier|
          errors << "corpus case #{name}: unknown modifier #{modifier.inspect}" unless modifiers.include?(modifier)
        end
      end
    end

    detail = "#{cases.length} cases, #{cases.sum { |test_case| Array(test_case['tokens']).length }} tokens"
    cases_path = File.join(dir, "corpus", "cases.json")
    return [errors, detail] unless File.file?(cases_path)

    declared = JSON.parse(File.read(cases_path))
    return [errors << "cases.json must be an array of cases", detail] unless declared.is_a?(Array)

    declared_names = {}
    declared.each do |test_case|
      unless test_case.is_a?(Hash) && test_case["name"].is_a?(String) && test_case["input"].is_a?(String) && test_case["tags"].is_a?(Array)
        errors << "cases.json entry missing name/input/tags: #{test_case.inspect}"
        next
      end
      name = test_case["name"]
      errors << "cases.json case #{name}: duplicate name" if declared_names[name]
      declared_names[name] = true
      errors << "cases.json case #{name}: tags must be lowercase kebab-case" unless test_case["tags"].all? { |tag| TAG.match?(tag.to_s) }
      unknown_keys = test_case.keys - %w[name input tags entry]
      errors << "cases.json case #{name}: unknown keys #{unknown_keys.join(', ')}" unless unknown_keys.empty?
    end
    corpus_signatures = cases.map { |test_case| ValidateCorpora.case_signature(test_case) }.sort
    declared_signatures = declared.map { |test_case| ValidateCorpora.case_signature(test_case) }.sort
    unless corpus_signatures == declared_signatures
      missing = corpus_signatures - declared_signatures
      extra = declared_signatures - corpus_signatures
      errors << "cases.json out of sync with corpus.json" \
                "#{missing.empty? ? '' : " (missing #{missing.map(&:first).join(', ')})"}" \
                "#{extra.empty? ? '' : " (extra #{extra.map(&:first).join(', ')})"}"
    end
    [errors, detail]
  rescue JSON::ParserError => e
    [["invalid JSON in corpus: #{e.message}"], "unreadable"]
  end

  def record_check(checks, name)
    begin
      errors, detail = yield
    rescue StandardError => e
      errors = ["#{e.class}: #{e.message}"]
      detail = nil
    end
    checks << { "name" => name, "errors" => Array(errors), "detail" => detail }
    errors
  end

  def static_checks(root, id, vocabulary:, schema_dir:, mapping:)
    checks = []
    layout_errors = check_layout(root, id)
    record_check(checks, "layout") { [layout_errors, "manifest, bindings, cases and corpus present"] }

    manifest = nil
    manifest_path = File.join(language_dir(root, id), "manifest.json")
    if File.file?(manifest_path)
      begin
        manifest = JSON.parse(File.read(manifest_path))
      rescue JSON::ParserError => e
        manifest = nil
        record_check(checks, "manifest-schema") { [["manifest.json is not valid JSON: #{e.message}"], nil] }
      end
    end

    if manifest
      record_check(checks, "manifest-schema") do
        [check_manifest_schema(manifest, schema_dir), "schema valid"]
      end
      record_check(checks, "manifest-contract") do
        [check_manifest_contract(root, id, manifest, vocabulary), "artifacts, entries and vocabulary version consistent"]
      end
      record_check(checks, "provenance-license") do
        errors = check_provenance(manifest)
        provenance = manifest["provenance"].is_a?(Hash) ? manifest["provenance"] : {}
        detail = "upstream=#{provenance['upstream']} version=#{provenance['upstream_version']} license=#{normalized_licenses(provenance['license']).join('+')}"
        [errors, detail]
      end
      record_check(checks, "grammar-source") do
        errors = check_grammar_source(root, id, manifest, mapping)
        source = manifest["grammar_source"].is_a?(Hash) ? manifest["grammar_source"] : {}
        detail = "#{source['path']}@#{source['commit']}"
        [errors, detail]
      end
    end

    parsed_smls = nil
    parse_errors = []
    smls_path = File.join(language_dir(root, id), "#{id}.smls")
    if File.file?(smls_path)
      parsed_smls, parse_errors = parse_smls(File.read(smls_path))
    else
      parse_errors = ["missing bindings #{id}.smls"]
    end

    if manifest
      record_check(checks, "projection") do
        errors = check_projection(root, id, manifest, parsed_smls)
        detail = if manifest.dig("grammar_source", "profile") == "parser"
                   "projection provenance chain consistent"
                 else
                   "tokenizer profile (no projection block)"
                 end
        [errors, detail]
      end
      record_check(checks, "bindings") do
        errors = check_bindings(root, id, manifest, parsed_smls, parse_errors, vocabulary)
        detail = "#{parsed_smls['bindings'].length} bindings, #{parsed_smls['embeds'].length} embeds"
        [errors, detail]
      end
      record_check(checks, "corpus") do
        check_corpus(root, id, manifest, vocabulary)
      end
    end

    [checks, manifest, parsed_smls]
  end

  # ------------------------------------------------------------------
  # Deterministic onboarding receipt
  # ------------------------------------------------------------------

  def receipt_path(root, id, receipt_dir: nil)
    File.join(root, receipt_dir || RECEIPT_DIR, "#{id}.json")
  end

  def build_receipt(root, id, manifest, checks, matrix_entry)
    dir = language_dir(root, id)
    corpus_path = File.join(dir, manifest["corpus"].to_s)
    profile = manifest.dig("grammar_source", "profile").to_s
    sources = {
      "manifest" => sha256_file(File.join(dir, "manifest.json")),
      "bindings" => sha256_file(File.join(dir, "#{id}.smls")),
      "cases" => sha256_file(File.join(dir, "corpus", "cases.json")),
      "corpus" => sha256_file(corpus_path),
      "grammar" => manifest.dig("grammar_source", "sha256").to_s
    }
    derived_path = File.join(dir, "#{id}.parg")
    sources["derived_grammar"] = sha256_file(derived_path) if profile == "parser" && File.file?(derived_path)

    provenance = manifest["provenance"].is_a?(Hash) ? manifest["provenance"] : {}
    receipt = {
      "kind" => RECEIPT_KIND,
      "schema_version" => "1.0.0",
      "tool" => TOOL,
      "language" => id,
      "profile" => profile,
      "tier" => matrix_entry["tier"],
      "sources" => sources,
      "provenance" => {
        "upstream" => provenance["upstream"],
        "upstream_version" => provenance["upstream_version"],
        "license" => normalized_licenses(manifest["license"]),
        "pygments_notice" => provenance["pygments_notice"],
        "attribution" => provenance["attribution"]
      },
      "capabilities" => matrix_entry["capabilities"],
      "checks" => checks.map { |check| { "name" => check["name"], "detail" => check["detail"] } },
      "summary" => { "checks" => checks.length, "passed" => checks.length }
    }
    Semalume::CanonicalJSON.with_checksum(receipt)
  end

  def verify_receipt(root, id, receipt)
    path = receipt_path(root, id)
    return [nil, nil] unless File.file?(path)

    current = JSON.parse(File.read(path))
    return [current, ["onboarding receipt checksum mismatch (receipts/onboarding/#{id}.json)"] ] unless
      current["checksum"] == Semalume::CanonicalJSON.checksum(current)

    expected = Semalume::CanonicalJSON.pretty(receipt)
    actual = Semalume::CanonicalJSON.pretty(Semalume::CanonicalJSON.canonicalize(current))
    return [current, []] if actual == expected

    [current, ["onboarding receipt is stale: run ruby tools/onboard_language.rb --language #{id} --write"]]
  rescue JSON::ParserError => e
    [nil, ["onboarding receipt receipts/onboarding/#{id}.json is not valid JSON: #{e.message}"]]
  end

  # ------------------------------------------------------------------
  # Staging overlay for --dry-run
  # ------------------------------------------------------------------

  def stage_overlay(root, out_dir, ids)
    FileUtils.mkdir_p(out_dir)
    %w[schema vocabulary].each do |entry|
      source = File.join(root, entry)
      next unless File.exist?(source)

      FileUtils.cp_r(source, File.join(out_dir, entry))
    end
    FileUtils.cp_r(File.join(root, "mapping"), File.join(out_dir, "mapping")) if File.directory?(File.join(root, "mapping"))
    FileUtils.cp_r(File.join(root, "receipts"), File.join(out_dir, "receipts")) if File.directory?(File.join(root, "receipts"))
    languages = File.join(out_dir, "languages")
    FileUtils.mkdir_p(languages)
    source_languages = File.join(root, "languages")
    if File.directory?(source_languages)
      Dir.children(source_languages).sort.each do |id|
        next if ids.include?(id)

        File.symlink(File.join(source_languages, id), File.join(languages, id))
      end
    end
    out_dir
  end

  # ------------------------------------------------------------------
  # Contribution input handling
  # ------------------------------------------------------------------

  def load_contribution(options, id)
    source = options[:from] || "template"
    raise "unknown --from source #{source.inspect} (expected one of #{SOURCES.join(', ')})" unless SOURCES.include?(source)

    raw = {}
    base_dir = nil
    files = {}
    input = options[:input] ? File.expand_path(options[:input]) : nil
    case source
    when "fixture"
      raise "--from fixture requires --input DIR" unless input && File.directory?(input)

      base_dir = input
      raw = read_contribution_json(File.join(input, "contribution.json"))
      files = resolve_contribution_files(base_dir, id, raw["files"])
      files["bindings"] ||= options[:smls] && File.expand_path(options[:smls])
      files["cases"] ||= options[:cases] && File.expand_path(options[:cases])
      files["corpus"] ||= options[:corpus] && File.expand_path(options[:corpus])
      files["grammar"] ||= options[:grammar] && File.expand_path(options[:grammar])
    when "template"
      if input && File.directory?(input)
        base_dir = input
        raw = read_contribution_json(File.join(input, "contribution.json"))
        files = resolve_contribution_files(base_dir, id, raw["files"])
      elsif input
        raise "--input #{input} not found" unless File.file?(input)

        base_dir = File.dirname(input)
        raw = read_contribution_json(input)
        files = resolve_contribution_files(base_dir, id, raw["files"])
      end
      files["bindings"] ||= options[:smls] && File.expand_path(options[:smls])
      files["cases"] ||= options[:cases] && File.expand_path(options[:cases])
      files["corpus"] ||= options[:corpus] && File.expand_path(options[:corpus])
      files["grammar"] ||= options[:grammar] && File.expand_path(options[:grammar])
    when "pygments", "rouge"
      raise "--from #{source} requires --input FILE (lexer metadata JSON)" unless input && File.file?(input)

      base_dir = File.dirname(input)
      raw = read_contribution_json(input)
      raw["provenance"] ||= {}
      %w[upstream_version upstream_class upstream_file upstream_tag upstream_checksum attribution deviations].each do |field|
        raw["provenance"][field] = raw[field] if raw["provenance"][field].nil? && !raw[field].nil?
      end
      raw["provenance"]["upstream"] ||= source
      raw["provenance"]["license"] ||= raw["license"] || (source == "rouge" ? ["MIT", "BSD-2-Clause"] : ["BSD-2-Clause"])
      if !raw["provenance"].key?("pygments_notice") && raw.key?("pygments_notice")
        raw["provenance"]["pygments_notice"] = raw["pygments_notice"]
      end
      raw["provenance"]["pygments_notice"] = true unless raw["provenance"].key?("pygments_notice")
      raw["license"] ||= raw["provenance"]["license"]
      files = resolve_contribution_files(base_dir, id, raw["files"])
      files["bindings"] ||= options[:smls] && File.expand_path(options[:smls])
      files["cases"] ||= options[:cases] && File.expand_path(options[:cases])
      files["corpus"] ||= options[:corpus] && File.expand_path(options[:corpus])
      files["grammar"] ||= options[:grammar] && File.expand_path(options[:grammar])
    when "antlr", "textmate", "treesitter", "prism", "lezer"
      raise "--from #{source} requires --input FILE" unless input && File.file?(input)

      base_dir = File.dirname(input)
      files["bindings"] = options[:smls] && File.expand_path(options[:smls])
      files["cases"] = options[:cases] && File.expand_path(options[:cases])
      files["corpus"] = options[:corpus] && File.expand_path(options[:corpus])
      files["grammar"] = options[:grammar] && File.expand_path(options[:grammar])
    end

    if raw["language"] && raw["language"] != id
      raise "contribution language #{raw['language'].inspect} does not match --language #{id.inspect}"
    end

    metadata = merge_contribution_metadata(raw, options, id, source)
    { "source" => source, "input" => input, "base_dir" => base_dir,
      "raw" => raw, "metadata" => metadata, "files" => files }
  end

  def read_contribution_json(path)
    raise "contribution file not found: #{path}" unless File.file?(path)

    data = JSON.parse(File.read(path))
    if data.key?("kind") && data["kind"] != CONTRIBUTION_KIND
      raise "#{path}: kind #{data['kind'].inspect}, expected #{CONTRIBUTION_KIND.inspect}"
    end
    if data.key?("schema_version") && data["schema_version"] != "1.0.0"
      raise "#{path}: schema_version #{data['schema_version'].inspect}, expected \"1.0.0\""
    end
    data
  rescue JSON::ParserError => e
    raise "#{path}: invalid JSON: #{e.message}"
  end

  def resolve_contribution_files(base_dir, id, declared)
    declared ||= {}
    files = {}
    resolved = {
      "bindings" => declared["bindings"] || "#{id}.smls",
      "cases" => declared["cases"] || "cases.json",
      "corpus" => declared["corpus"] || "corpus.json",
      "grammar" => declared["grammar"]
    }
    resolved.each do |key, relative|
      next if relative.nil?

      path = File.expand_path(relative, base_dir)
      files[key] = path if File.file?(path)
    end
    files
  end

  def merge_contribution_metadata(raw, options, id, source)
    provenance = raw["provenance"].is_a?(Hash) ? raw["provenance"].dup : {}
    provenance["upstream"] = options[:upstream] if options[:upstream]
    provenance["upstream_version"] = options[:upstream_version] if options[:upstream_version]
    provenance["upstream_class"] = options[:upstream_class] if options[:upstream_class]
    provenance["upstream_file"] = options[:upstream_file] if options[:upstream_file]
    provenance["upstream_tag"] = options[:upstream_tag] if options[:upstream_tag]
    provenance["upstream_checksum"] = options[:upstream_checksum] if options[:upstream_checksum]
    provenance["license"] = split_list(options[:license]) if options[:license] && !options[:license].empty?
    provenance["attribution"] = options[:attribution] if options[:attribution]
    provenance["pygments_notice"] = options[:pygments_notice] unless options[:pygments_notice].nil?
    provenance["ported_by"] = options[:ported_by] if options[:ported_by]
    provenance["ported_at"] = options[:ported_at] if options[:ported_at]
    provenance["deviations"] = options[:deviations] if options[:deviations] && !options[:deviations].empty?
    provenance["deviations"] = [] unless provenance.key?("deviations")
    provenance["pygments_notice"] = false unless provenance.key?("pygments_notice")
    upstream = provenance["upstream"].to_s
    if provenance["pygments_notice"].nil? && (upstream.downcase.include?("rouge") || upstream.downcase.include?("pygments"))
      provenance["pygments_notice"] = true
    end
    if provenance["attribution"].to_s.empty? && !upstream.empty?
      version = provenance["upstream_version"].to_s
      license_text = normalized_licenses(provenance["license"]).join(" and ")
      display = { "pygments" => "Pygments", "rouge" => "Rouge" }.fetch(upstream.downcase, upstream)
      provenance["attribution"] = "Port based on #{display} #{version} (#{license_text}).".strip
    end
    provenance["ported_by"] ||= git_user_name
    provenance["ported_at"] ||= options[:today] || Time.now.strftime("%Y-%m-%d")

    license = raw["license"] || provenance["license"]
    license = split_list(options[:license]) if options[:license] && !options[:license].empty?
    license = provenance["license"] if license.nil? || Array(license).empty?

    profile = options[:profile] || raw["profile"] || "tokenizer"
    entries = raw["entries"] || [{ "name" => "main", "grammar_entry" => options[:grammar_entry] || "main" }]
    entries = [{ "name" => "main", "grammar_entry" => options[:grammar_entry] }] if options[:grammar_entry]
    default_entry = raw["default_entry"] || options[:default_entry] || entries.first["grammar_entry"] || "main"

    {
      "language" => id,
      "title" => options[:title] || raw["title"] || id.split("_").map(&:capitalize).join(" "),
      "description" => options[:description] || raw["description"],
      "version" => options[:version] || raw["version"] || "1.0.0",
      "aliases" => options[:aliases] || raw["aliases"] || [],
      "filenames" => options[:filenames] || raw["filenames"] || [],
      "mimetypes" => options[:mimetypes] || raw["mimetypes"] || [],
      "tags" => options[:tags] || raw["tags"] || ["language", id],
      "profile" => profile,
      "entries" => entries,
      "default_entry" => default_entry,
      "provenance" => provenance,
      "license" => license,
      "grammar_source" => raw["grammar_source"],
      "mapping_entry" => raw["mapping_entry"],
      "projection" => raw["projection"],
      "files" => raw["files"],
      "source" => source,
      "input" => options[:input] ? File.expand_path(options[:input]) : nil
    }
  end

  def git_user_name
    out, status = Open3.capture2("git", "config", "user.name")
    status.success? ? out.strip : nil
  rescue StandardError
    nil
  end

  # ------------------------------------------------------------------
  # Scaffold generation (migration sources)
  # ------------------------------------------------------------------

  def migration_role_map(source, input_path, id)
    map = {}
    Dir.mktmpdir("onboard-migration") do |tmp|
      report_path = File.join(tmp, "report.json")
      case source
      when "antlr"
        mapping = File.join(Ecosystem::MAPPING_DIR, "antlr-token-roles.tsv")
        report = AntlrLexer.run(input: input_path, out_dir: tmp, id: id, vocabulary: Ecosystem::DEFAULT_VOCABULARY, mapping: mapping)
        report["tokens"].each { |token| map[token["capture"].downcase.gsub("_", ".")] = token["role"] }
        return {
          "parg" => File.read(File.join(tmp, "#{id}.parg")),
          "smls" => File.read(File.join(tmp, "#{id}.smls")),
          "report" => report
        }
      when "textmate"
        report = TextmateScopes.run(input: input_path, mapping: File.join(Ecosystem::MAPPING_DIR, "textmate-scopes.tsv"),
                                    vocabulary: Ecosystem::DEFAULT_VOCABULARY, output: report_path)
        report["entries"].each do |entry|
          next unless entry["role"]

          key = (entry["matched"] || entry["selector"]).to_s.downcase
          map[key] = entry["role"]
          map[key.gsub(".", "_")] = entry["role"]
        end
      when "treesitter"
        report = TreesitterHighlights.run(input: input_path, mapping: File.join(Ecosystem::MAPPING_DIR, "treesitter-captures.tsv"),
                                          vocabulary: Ecosystem::DEFAULT_VOCABULARY, output: report_path)
        report["captures"].each do |capture, value|
          key = capture.to_s.delete_prefix("@").downcase
          map[key] = value["role"]
          map[key.gsub(".", "_")] = value["role"]
        end
      when "prism", "lezer"
        mapping_name = source == "prism" ? "prism-tokens.tsv" : "lezer-tags.tsv"
        report = PrismLezer.run(ecosystem: source, input: input_path, mapping: File.join(Ecosystem::MAPPING_DIR, mapping_name),
                                vocabulary: Ecosystem::DEFAULT_VOCABULARY, output: report_path)
        report["entries"].each do |entry|
          next unless entry["role"]

          key = entry["token"].to_s.downcase
          map[key] = entry["role"]
          map[key.gsub("-", ".")] = entry["role"]
        end
      else
        return { "role_map" => {}, "report" => nil }
      end
      { "role_map" => map, "report" => report }
    end
  end

  def prepare_contribution(root, id, contribution, options)
    meta = contribution["metadata"]
    files = contribution["files"]
    source = contribution["source"]
    vocabulary = load_vocabulary(root)
    mapping = load_mapping(root)

    raise "invalid language id #{id.inspect}" unless ID.match?(id)
    raise "description is required (--description or contribution.description)" if meta["description"].to_s.empty?

    bindings_text = nil
    bindings_path = files["bindings"]
    if bindings_path && File.file?(bindings_path)
      bindings_text = File.read(bindings_path)
    end

    grammar_text = nil
    grammar_path = files["grammar"]
    if grammar_path && File.file?(grammar_path)
      grammar_text = File.read(grammar_path)
    end

    migration = nil
    role_map = {}
    if %w[antlr textmate treesitter prism lezer].include?(source)
      migration = migration_role_map(source, contribution["input"], id)
      role_map = migration["role_map"] || {}
      grammar_text ||= migration["parg"]
      bindings_text ||= migration["smls"]
    end

    if bindings_text.nil?
      if grammar_text
        captures = parg_captures(grammar_text)
        raise "no captures (`as <name>`) found in the grammar; pass --smls FILE" if captures.empty?

        entry = meta["entries"].first["grammar_entry"]
        bindings_text = scaffold_smls(id, "#{id}.parg", entry, captures, role_map, vocabulary["roles"])
      else
        raise "bindings missing: pass --smls FILE, --grammar FILE (captures scaffold) or a contribution files.bindings"
      end
    end

    cases_text = nil
    cases_path = files["cases"]
    cases_text = File.read(cases_path) if cases_path && File.file?(cases_path)
    raise "corpus seed cases missing: pass --cases FILE or a contribution files.cases" if cases_text.nil?

    cases = JSON.parse(cases_text)
    raise "cases must be a JSON array" unless cases.is_a?(Array) && !cases.empty?

    corpus_text = nil
    corpus_path = files["corpus"]
    corpus_text = File.read(corpus_path) if corpus_path && File.file?(corpus_path)

    grammar_source = build_grammar_source(root, id, meta, mapping, grammar_text, grammar_path, options)
    derived_grammar_text = nil
    projection = meta["projection"]
    if meta["profile"] == "parser"
      derived_grammar_text = grammar_text
      deep_path = options[:deep_grammar]
      if (projection.nil? || derived_grammar_text.nil?) && deep_path && File.file?(deep_path)
        semalume_bin = resolve_semalume_bin(root, options)
        if semalume_bin
          Dir.mktmpdir("onboard-tailor") do |out_dir|
            embed_count = Onboarding.parse_smls(bindings_text)[0]["embeds"].length
            TailorLiteGrammar.run_tailor(semalume_bin: semalume_bin, language: id, deep_grammar: File.expand_path(deep_path),
                                         smls: write_temp_smls(bindings_text, out_dir, id), out_dir: out_dir)
            report = JSON.parse(File.read(File.join(out_dir, "extraction-report.json")))
            derived_grammar_text = File.read(File.join(out_dir, "#{id}.parg"))
            projection = TailorLiteGrammar.projection_provenance(
              report: report, embed_count: embed_count,
              tool_version: TailorLiteGrammar.bin_version(semalume_bin)
            )
          end
        end
      end
    end

    {
      "metadata" => meta,
      "bindings_text" => bindings_text,
      "cases_text" => normalize_cases_text(cases),
      "corpus_text" => corpus_text,
      "grammar_source" => grammar_source,
      "grammar_text" => meta["profile"] == "parser" ? nil : grammar_text,
      "derived_grammar_text" => derived_grammar_text,
      "projection" => projection,
      "migration" => migration,
      "vocabulary" => vocabulary
    }
  end

  def write_temp_smls(bindings_text, dir, id)
    path = File.join(dir, "#{id}.smls")
    File.write(path, bindings_text)
    path
  end

  def normalize_cases_text(cases)
    JSON.pretty_generate(cases) + "\n"
  end

  def build_grammar_source(root, id, meta, mapping, grammar_text, grammar_path, options)
    mapping_source = mapping["source"] || {}
    entry = mapping["languages"].is_a?(Hash) ? mapping["languages"][id] : nil
    declared = meta["grammar_source"]
    if declared
      return declared
    end

    if entry && entry["active"]
      profile = meta["profile"]
      expected = profile == "parser" ? entry["deep"] : entry["tokenizer"]
      if expected
        return {
          "repository" => expected["repository"] || "parsanol/grammars",
          "branch" => mapping_source["branch"] || "main",
          "commit" => mapping_source["commit"],
          "profile" => profile,
          "path" => expected["path"],
          "sha256" => expected["sha256"]
        }
      end
    end

    grammar_file = if grammar_text
                     nil
                   elsif grammar_path && File.file?(grammar_path)
                     grammar_path
                   elsif options[:grammar] && File.file?(options[:grammar])
                     options[:grammar]
                   end
    sha = options[:grammar_sha256]
    sha ||= sha256_text(grammar_text) if grammar_text
    sha ||= sha256_file(grammar_file) if grammar_file
    if sha.nil?
      raise "grammar_source missing: pass --grammar FILE (grammar source), a contribution grammar_source, or mapping entry"
    end

    commit = options[:grammar_commit] || mapping_source["commit"]
    raise "grammar_source.commit missing (pass --grammar-commit or pin mapping/parsanol-grammars.json)" if commit.to_s.empty?

    {
      "repository" => "parsanol/grammars",
      "branch" => options[:grammar_branch] || mapping_source["branch"] || "main",
      "commit" => commit,
      "profile" => meta["profile"],
      "path" => options[:grammar_path] || (meta["profile"] == "parser" ? "grammars/#{id}.parg" : "lite/grammars/#{id}.parg"),
      "sha256" => sha
    }
  end

  # ------------------------------------------------------------------
  # Writing language files, mapping, manifest, receipts
  # ------------------------------------------------------------------

  def build_manifest(prepared, id)
    meta = prepared["metadata"]
    grammar_source = prepared["grammar_source"]
    bindings_text = prepared["bindings_text"]
    profile = meta["profile"]

    grammar_sha = if profile == "parser"
                    sha256_text(prepared["derived_grammar_text"])
                  else
                    grammar_source["sha256"]
                  end
    manifest = {
      "kind" => "semalume.language",
      "schema_version" => "1.0.0",
      "id" => id,
      "title" => meta["title"],
      "description" => meta["description"],
      "version" => meta["version"],
      "aliases" => meta["aliases"],
      "filenames" => meta["filenames"],
      "mimetypes" => meta["mimetypes"],
      "entries" => meta["entries"],
      "default_entry" => meta["default_entry"],
      "artifacts" => {
        "grammar" => { "path" => "#{id}.parg", "source_hash" => grammar_sha },
        "semantics" => { "path" => "#{id}.smls", "source_hash" => sha256_text(bindings_text) }
      },
      "vocabulary_version" => prepared["vocabulary"]["version"],
      "capability_tier" => profile == "parser" ? "parser" : "tokenizer",
      "service_model" => {
        "capabilities" => {
          "highlighting" => { "status" => "available", "component" => "syntax+classification" },
          "parser" => { "status" => "deferred" },
          "semantic_overlay" => { "status" => "deferred" },
          "semantic_lint" => { "status" => "deferred" },
          "semantic_tokens" => { "status" => "deferred" },
          "diagnostics" => { "status" => "available" },
          "navigation" => { "status" => "available", "component" => "lsp+smp:generic" },
          "recovery" => { "status" => "available" },
          "embedded_languages" => { "status" => "not-applicable" },
          "formatting" => { "status" => "deferred" }
        },
        "components" => [
          { "name" => "syntax", "version" => "1.0.0", "capabilities" => ["highlighting", "recovery", "diagnostics"] },
          { "name" => "classification", "version" => "1.0.0", "capabilities" => ["highlighting"] }
        ]
      },
      "provenance" => meta["provenance"],
      "license" => meta["license"],
      "corpus" => "corpus/corpus.json",
      "tags" => meta["tags"],
      "grammar_source" => grammar_source
    }
    manifest["projection"] = prepared["projection"] if profile == "parser" && prepared["projection"]
    manifest
  end

  def mapping_entry_for(prepared, id)
    meta = prepared["metadata"]
    return meta["mapping_entry"] if meta["mapping_entry"]

    grammar_source = prepared["grammar_source"]
    profile = meta["profile"]
    return nil if profile == "parser"

    {
      "tokenizer" => {
        "repository" => "parsanol/grammars",
        "profile" => "tokenizer",
        "path" => grammar_source["path"],
        "sha256" => grammar_source["sha256"]
      },
      "deep" => nil,
      "deep_candidates" => [],
      "active" => "tokenizer"
    }
  end

  def merge_mapping_entry(root, id, entry)
    path = File.join(root, MAPPING_PATH)
    mapping = JSON.parse(File.read(path))
    languages = mapping["languages"] ||= {}
    if languages.key?(id)
      unless Semalume::CanonicalJSON.generate(languages[id]) == Semalume::CanonicalJSON.generate(entry)
        raise "#{MAPPING_PATH} entry for #{id} differs from the contribution mapping_entry (mapping is derived from parsanol/grammars; run tools/parsanol_sync.rb --write-mapping)"
      end
      return false
    end
    languages[id] = entry
    mapping["languages"] = languages.sort.to_h
    mapping["source"] ||= {}
    mapping["source"]["lite_grammars"] = mapping["languages"].length if mapping["source"].key?("lite_grammars")
    File.write(path, render(mapping))
    true
  end

  def write_language_files(root, id, prepared, options)
    dir = language_dir(root, id)
    raise "language #{id} already exists (use --check or --write without --from to refresh receipts)" if File.file?(File.join(dir, "manifest.json"))

    meta = prepared["metadata"]
    FileUtils.mkdir_p(File.join(dir, "corpus"))
    File.write(File.join(dir, "#{id}.smls"), prepared["bindings_text"])
    File.write(File.join(dir, "corpus", "cases.json"), prepared["cases_text"])
    if prepared["corpus_text"]
      File.write(File.join(dir, "corpus", "corpus.json"), prepared["corpus_text"])
    end
    if meta["profile"] == "parser"
      raise "parser profile contribution requires a derived grammar (files.grammar or --deep-grammar with semalume-rs)" if prepared["derived_grammar_text"].nil?

      File.write(File.join(dir, "#{id}.parg"), prepared["derived_grammar_text"])
    elsif prepared["grammar_text"]
      File.write(File.join(dir, "#{id}.parg"), prepared["grammar_text"])
    end

    mapping_entry = mapping_entry_for(prepared, id)
    merge_mapping_entry(root, id, mapping_entry) if mapping_entry

    manifest = build_manifest(prepared, id)
    File.write(File.join(dir, "manifest.json"), render(manifest))
    manifest
  end

  # ------------------------------------------------------------------
  # Corpus building (reference engine)
  # ------------------------------------------------------------------

  # Refreshes the manifest semantics source hash from the edited bindings when
  # extending an existing language. Grammar/projection hashes stay owned by
  # the grammar pin (parsanol_sync.rb) and the tailor gate
  # (tailor_lite_grammar.rb), so stale derived grammars are never masked.
  def refresh_manifest_hashes(root, id)
    path = File.join(language_dir(root, id), "manifest.json")
    return false unless File.file?(path)

    manifest = JSON.parse(File.read(path))
    semantics = manifest.dig("artifacts", "semantics", "path").to_s
    return false if semantics.empty?

    semantics_path = File.join(language_dir(root, id), semantics)
    return false unless File.file?(semantics_path)

    actual = sha256_file(semantics_path)
    return false if manifest.dig("artifacts", "semantics", "source_hash") == actual

    manifest["artifacts"]["semantics"]["source_hash"] = actual
    File.write(path, render(manifest))
    true
  end

  def resolve_semalume_bin(root, options)
    candidates = []
    candidates << options[:semalume_bin] if options[:semalume_bin]
    candidates << ENV["SEMALUME_RS_BIN"] if ENV["SEMALUME_RS_BIN"]
    candidates << File.expand_path("../semalume-rs/target/release/semalume-rs", root)
    candidates.each do |candidate|
      return File.expand_path(candidate) if candidate && File.executable?(candidate)
    end
    nil
  end

  def resolve_semalume_ruby(root, options)
    candidates = []
    candidates << options[:semalume_ruby] if options[:semalume_ruby]
    candidates << ENV["SEMALUME_RUBY"] if ENV["SEMALUME_RUBY"]
    candidates << File.expand_path("../semalume-ruby", root)
    candidates.each do |candidate|
      next unless candidate

      dir = File.expand_path(candidate)
      return dir if File.file?(File.join(dir, "exe", "semalume")) && File.directory?(File.join(dir, "lib"))
    end
    nil
  end

  def corpus_payload(artifacts_dir, id, cases, semalume_bin)
    grammar_artifact = File.join(artifacts_dir, "languages", id, "#{id}.parg.json")
    classification = File.join(artifacts_dir, "languages", id, "#{id}.smls.json")
    unless File.file?(grammar_artifact) && File.file?(classification)
      raise "missing compiled artifacts for #{id} under #{artifacts_dir} (build them with semalume build --only languages)"
    end

    output_cases = cases.map do |test_case|
      stream = BuildCorpus.tokenize(semalume_bin, grammar_artifact, classification, test_case.fetch("input"), test_case["entry"])
      cursor = 0
      stream.fetch("tokens").each do |token|
        raise "non-contiguous token stream for #{test_case['name']}" unless token["offset"] == cursor

        cursor += token["length"]
      end
      raise "tokens do not reconstruct input for #{test_case['name']}" unless cursor == test_case["input"].bytesize

      record = {
        "name" => test_case.fetch("name"),
        "input" => test_case.fetch("input"),
        "tags" => Array(test_case["tags"]),
        "tokens" => stream.fetch("tokens")
      }
      record["entry"] = test_case["entry"] if test_case["entry"]
      record["diagnostics"] = stream["diagnostics"] if stream["diagnostics"] && !stream["diagnostics"].empty?
      record
    end
    {
      "kind" => "semalume.corpus",
      "schema_version" => "1.0.0",
      "language" => id,
      "artifacts" => {
        "grammar_checksum" => BuildCorpus.artifact_checksum(grammar_artifact),
        "semantics_checksum" => BuildCorpus.artifact_checksum(classification)
      },
      "cases" => output_cases
    }
  end

  def build_corpus_for(root, id, options)
    cases_path = File.join(language_dir(root, id), "corpus", "cases.json")
    raise "missing #{cases_path}" unless File.file?(cases_path)

    cases = JSON.parse(File.read(cases_path))
    semalume_bin = resolve_semalume_bin(root, options)
    raise "semalume-rs binary not found (pass --semalume-bin or set SEMALUME_RS_BIN)" unless semalume_bin

    artifacts = options[:artifacts_dir] ? File.expand_path(options[:artifacts_dir]) : nil
    if artifacts && File.file?(File.join(artifacts, "languages", id, "#{id}.parg.json")) &&
       File.file?(File.join(artifacts, "languages", id, "#{id}.smls.json"))
      return corpus_payload(artifacts, id, cases, semalume_bin)
    end

    semalume_ruby = resolve_semalume_ruby(root, options)
    raise "compiled artifacts missing for #{id}: pass --artifacts-dir DIR or --semalume-ruby DIR" if semalume_ruby.nil?

    Dir.mktmpdir("onboard-build") do |tmp|
      roots = File.join(tmp, "roots")
      closure = LanguageClosure.source_closure(root, [id])
      FileUtils.mkdir_p(File.join(roots, "grammars", "languages"))
      closure.each do |dep|
        File.symlink(File.join(root, "languages", dep), File.join(roots, "grammars", "languages", dep))
      end
      exe = File.join(semalume_ruby, "exe", "semalume")
      lib = File.join(semalume_ruby, "lib")
      output, status = Open3.capture2e(
        "ruby", "-I", lib, exe, "build", "--only", "languages",
        "--roots", roots, "--vocabulary", File.join(root, VOCABULARY_PATH)
      )
      raise "semalume build failed:\n#{output}" unless status.success?

      artifacts_dir = File.join(roots, "build", "artifacts")
      smll_path = File.join(language_dir(root, id), "#{id}.smll")
      if File.file?(smll_path)
        artifact = SemanticLintCompiler.compile(File.read(smll_path), source_path: smll_path)
        out = File.join(artifacts_dir, "languages", id, "#{id}.smll.json")
        FileUtils.mkdir_p(File.dirname(out))
        File.write(out, Semalume::CanonicalJSON.pretty(artifact))
      end
      corpus_payload(artifacts_dir, id, cases, semalume_bin)
    end
  end

  # ------------------------------------------------------------------
  # Engine checks (optional; not part of the deterministic receipt)
  # ------------------------------------------------------------------

  def projection_engine_check(root, id, manifest, options)
    return [[], "skipped (not a parser-profile language)"] unless manifest.dig("grammar_source", "profile") == "parser"

    semalume_bin = resolve_semalume_bin(root, options)
    deep_grammar = options[:deep_grammar]
    deep_grammar ||= begin
      parsanol = options[:parsanol] ? File.expand_path(options[:parsanol]) : nil
      path = manifest.dig("grammar_source", "path").to_s
      parsanol && !path.empty? ? File.join(parsanol, path) : nil
    end
    unless semalume_bin && deep_grammar && File.file?(deep_grammar)
      return [[], "skipped (semalume-rs binary or deep grammar not available; CI projection-gate covers this)"]
    end

    dir = language_dir(root, id)
    smls_path = File.join(dir, "#{id}.smls")
    committed = File.join(dir, "#{id}.parg")
    errors = []
    begin
      Dir.mktmpdir("onboard-tailor") do |out_dir|
        TailorLiteGrammar.run_tailor(semalume_bin: semalume_bin, language: id,
                                     deep_grammar: File.expand_path(deep_grammar), smls: smls_path, out_dir: out_dir)
        report = JSON.parse(File.read(File.join(out_dir, "extraction-report.json")))
        derived = File.join(out_dir, "#{id}.parg")
        if !File.file?(committed)
          errors << "missing committed derived grammar #{id}.parg"
        elsif File.binread(derived) != File.binread(committed)
          errors << "#{id}.parg drifted from the deep grammar extraction (re-run tools/tailor_lite_grammar.rb --write)"
        end
        embed_count = Onboarding.parse_smls(File.read(smls_path))[0]["embeds"].length
        provenance = TailorLiteGrammar.projection_provenance(report: report, embed_count: embed_count,
                                                              tool_version: TailorLiteGrammar.bin_version(semalume_bin))
        current = manifest["projection"] || {}
        errors << "manifest projection provenance drifted (review selectors/embeds, then re-run tools/tailor_lite_grammar.rb --write)" unless
          TailorLiteGrammar::PROJECTION_FIELDS.all? { |field| current[field] == provenance[field] }
      end
    rescue StandardError => e
      errors << "tailor extraction failed: #{e.message}"
    end
    [errors, errors.empty? ? "re-extracted with semalume-rs tailor" : nil]
  end

  def corpus_engine_check(root, id, manifest, options)
    artifacts_dir = options[:artifacts_dir] ? File.expand_path(options[:artifacts_dir]) : nil
    semalume_bin = resolve_semalume_bin(root, options)
    corpus_path = File.join(language_dir(root, id), manifest["corpus"].to_s)
    unless artifacts_dir && semalume_bin && File.file?(corpus_path)
      return [[], "skipped (no --artifacts-dir/semalume-rs binary; CI validate job covers this)"]
    end

    begin
      corpus = JSON.parse(File.read(corpus_path))
      errors = TailorLiteGrammar.verify_corpus_tokens(semalume_bin: semalume_bin, artifacts_dir: artifacts_dir,
                                                      language: id, corpus: corpus)
      [errors, errors.empty? ? "corpus token streams equal compiled artifacts" : nil]
    rescue StandardError => e
      [["corpus token replay failed: #{e.message}"], nil]
    end
  end

  # ------------------------------------------------------------------
  # Root-level capability matrix gate
  # ------------------------------------------------------------------

  def capability_matrix_gate(root)
    matrix, entries, errors = CapabilityMatrix.validate(root)
    receipt_path = File.join(root, MATRIX_RECEIPT)
    drift = []
    rendered = CapabilityMatrix.render(matrix)
    if File.file?(receipt_path)
      drift << "capability matrix receipt is stale: run ruby tools/capability_matrix.rb --write" unless File.read(receipt_path) == rendered
    else
      drift << "missing #{MATRIX_RECEIPT}: run ruby tools/capability_matrix.rb --write"
    end
    entries_by_id = entries.to_h { |entry| [entry["id"], entry] }
    { "matrix" => matrix, "entries" => entries_by_id, "errors" => errors, "receipt_errors" => drift }
  end

  def filter_matrix_errors(errors, ids, all_ids)
    selected = ids.to_h { |id| [id, true] }
    errors.select do |error|
      match = /\A([a-z][a-z0-9_]*): /.match(error)
      if match && all_ids.include?(match[1])
        selected[match[1]]
      else
        true
      end
    end
  end

  # ------------------------------------------------------------------
  # Check flow
  # ------------------------------------------------------------------

  def run_checks(root, ids, options, matrix_gate: nil)
    schema_dir = File.join(root, "schema")
    schema_dir = Semalume::DataSupport.default_schema_dir unless File.directory?(schema_dir)
    vocabulary = load_vocabulary(root)
    mapping = load_mapping(root)
    matrix_gate ||= capability_matrix_gate(root)
    all_ids = language_ids(root)
    engine_enabled = ids.length <= 5 && !options[:all]

    results = ids.map do |id|
      errors = []
      errors << "language #{id} not found in languages/" unless File.directory?(language_dir(root, id))
      checks, manifest, _parsed = static_checks(root, id, vocabulary: vocabulary, schema_dir: schema_dir, mapping: mapping)

      matrix_errors = filter_matrix_errors(matrix_gate["errors"], [id], all_ids) + matrix_gate["receipt_errors"]
      checks << { "name" => "capability-matrix", "errors" => matrix_errors,
                  "detail" => matrix_gate["entries"][id] ? "tier #{matrix_gate['entries'][id]['tier']}" : nil }

      if manifest && engine_enabled
        begin
          projection_errors, projection_detail = projection_engine_check(root, id, manifest, options)
        rescue StandardError => e
          projection_errors = ["#{e.class}: #{e.message}"]
          projection_detail = nil
        end
        checks << { "name" => "projection-extraction", "errors" => projection_errors, "detail" => projection_detail }

        begin
          corpus_errors, corpus_detail = corpus_engine_check(root, id, manifest, options)
        rescue StandardError => e
          corpus_errors = ["#{e.class}: #{e.message}"]
          corpus_detail = nil
        end
        checks << { "name" => "corpus-token-replay", "errors" => corpus_errors, "detail" => corpus_detail }
      end

      receipt = nil
      if manifest && matrix_gate["entries"][id] && checks.all? { |check| check["errors"].empty? }
        # Engine-dependent checks (tailor extraction, token replay) are
        # environment-specific and stay out of the deterministic receipt.
        receipt_checks = checks.reject { |check| ENGINE_CHECKS.include?(check["name"]) }
        receipt = build_receipt(root, id, manifest, receipt_checks, matrix_gate["entries"][id])
      end
      receipt_errors = []
      receipt_path = receipt_path(root, id)
      if File.file?(receipt_path) && !options[:skip_receipt_verification]
        if receipt
          _current, receipt_errors = verify_receipt(root, id, receipt)
        else
          receipt_errors = [] # static checks already report why a fresh receipt cannot be derived
        end
      elsif options[:require_receipt]
        receipt_errors = ["missing onboarding receipt #{RECEIPT_DIR}/#{id}.json (run ruby tools/onboard_language.rb --language #{id} --write)"]
      end
      checks << { "name" => "onboarding-receipt", "errors" => receipt_errors,
                  "detail" => File.file?(receipt_path) ? "#{RECEIPT_DIR}/#{id}.json current" : "not recorded (optional)" }

      checks.each { |check| errors.concat(check["errors"].map { |error| "#{check['name']}: #{error}" }) }
      { "language" => id, "checks" => checks, "errors" => errors, "manifest" => manifest, "receipt" => receipt }
    end
    results
  end

  def print_check_results(results, options, root)
    total_errors = 0
    results.each do |result|
      result["errors"].each do |error|
        warn "onboarding: #{result['language']}: #{error}"
      end
      total_errors += result["errors"].length
    end
    if total_errors.zero?
      if results.length == 1
        passed = results.first["checks"].count { |check| check["errors"].empty? }
        skipped = results.first["checks"].count { |check| check["detail"].to_s.start_with?("skipped") }
        receipt_note = File.file?(receipt_path(root, results.first["language"])) ? ", onboarding receipt current" : ""
        puts "onboarding check: #{results.first['language']} ok (#{passed} checks passed, #{skipped} engine checks skipped)#{receipt_note}"
      else
        puts "onboarding check: #{results.length} languages ok"
      end
      0
    else
      warn "onboarding check: #{total_errors} error(s) in #{results.count { |result| !result['errors'].empty? }} language(s)"
      1
    end
  end

  # ------------------------------------------------------------------
  # Write flow
  # ------------------------------------------------------------------

  def write_flow(root, id, options)
    root = File.expand_path(root)
    if options[:from]
      contribution = load_contribution(options, id)
      prepared = prepare_contribution(root, id, contribution, options)
      manifest = write_language_files(root, id, prepared, options)
      puts "wrote languages/#{id}/#{id}.smls, corpus/cases.json#{manifest ? ', manifest.json' : ''}" \
           "#{prepared['grammar_text'] ? ", #{id}.parg" : ''}" \
           "#{prepared['corpus_text'] ? ', corpus/corpus.json' : ''}"
    elsif !File.directory?(language_dir(root, id))
      raise "language #{id} not found in languages/ (pass --from SOURCE to scaffold it)"
    else
      puts "refreshed artifact source hashes for languages/#{id}/manifest.json" if refresh_manifest_hashes(root, id)
    end

    if options[:build_corpus]
      corpus = build_corpus_for(root, id, options)
      write_json(File.join(language_dir(root, id), "corpus", "corpus.json"), corpus)
      puts "wrote languages/#{id}/corpus/corpus.json (#{corpus['cases'].length} cases)"
    end

    corpus_path = File.join(language_dir(root, id), "corpus", "corpus.json")
    unless File.file?(corpus_path)
      raise "missing languages/#{id}/corpus/corpus.json: pass --corpus FILE, --build-corpus, or generate it with tools/build_corpus.rb"
    end

    changed, sync_errors = CapabilityMatrix.write_manifests(root)
    unless sync_errors.empty?
      sync_errors.first(40).each { |error| warn "onboarding: capability-matrix: #{error}" }
      return 1
    end
    puts "capability matrix: synced #{changed} manifest(s)"

    matrix, matrix_entries, matrix_errors = CapabilityMatrix.validate(root)
    unless matrix_errors.empty?
      matrix_errors.first(40).each { |error| warn "onboarding: capability-matrix: #{error}" }
      return 1
    end
    matrix_path = File.join(root, MATRIX_RECEIPT)
    FileUtils.mkdir_p(File.dirname(matrix_path))
    File.write(matrix_path, CapabilityMatrix.render(matrix))
    puts "wrote #{MATRIX_RECEIPT}"

    gate = {
      "matrix" => matrix,
      "entries" => matrix_entries.to_h { |entry| [entry["id"], entry] },
      "errors" => matrix_errors,
      "receipt_errors" => []
    }
    check_options = options.merge(skip_receipt_verification: true)
    results = run_checks(root, [id], check_options, matrix_gate: gate)
    result = results.first
    code = print_check_results(results, options, root)
    return code unless code.zero?

    return 0 if options[:no_receipt]

    receipt = result["receipt"]
    raise "onboarding receipt could not be derived" if receipt.nil?

    path = receipt_path(root, id)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, Semalume::CanonicalJSON.pretty(receipt))
    puts "wrote #{RECEIPT_DIR}/#{id}.json"
    0
  end

  def dry_run_flow(root, id, options)
    root = File.expand_path(root)
    out_dir = options[:out] ? File.expand_path(options[:out]) : nil
    raise "--dry-run requires a single --language" unless id

    Dir.mktmpdir("onboard-dry-run") do |tmp|
      overlay = out_dir || File.join(tmp, "root")
      stage_overlay(root, overlay, [id])
      staged_options = options.merge(root: overlay)
      begin
        code = write_flow(overlay, id, staged_options)
      rescue StandardError => e
        warn "onboarding dry-run: #{e.message}"
        code = 1
      end
      puts "onboarding dry-run: staged registry at #{overlay}" if out_dir
      puts "onboarding dry-run: nothing written to #{root}"
      code
    end
  end

  # ------------------------------------------------------------------
  # CLI
  # ------------------------------------------------------------------

  def main(argv)
    options = {
      root: ROOT,
      languages: [],
      from: nil,
      input: nil,
      out: nil,
      write: false,
      dry_run: false,
      check: false,
      all: false,
      require_receipt: false,
      no_receipt: false,
      json: false,
      aliases: nil,
      filenames: nil,
      mimetypes: nil,
      tags: nil,
      license: nil,
      deviations: nil,
      profile: nil,
      grammar_entry: nil,
      default_entry: nil,
      semalume_bin: nil,
      semalume_ruby: nil,
      artifacts_dir: nil,
      deep_grammar: nil,
      parsanol: nil,
      build_corpus: false,
      pygments_notice: nil
    }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/onboard_language.rb --language ID [--check | --write | --dry-run] [options]"
      opts.on("--root DIR", "registry root (default #{ROOT})") { |value| options[:root] = File.expand_path(value) }
      opts.on("--language IDS", "language id(s), comma-separated or repeated") { |value| options[:languages].concat(split_list(value)) }
      opts.on("--all", "check every registered language") { options[:all] = true }
      opts.on("--from SOURCE", "onboarding source (#{SOURCES.join(', ')})") { |value| options[:from] = value }
      opts.on("--input PATH", "source input file or contribution directory") { |value| options[:input] = value }
      opts.on("--out DIR", "keep the staged registry from --dry-run at DIR") { |value| options[:out] = value }
      opts.on("--check", "run the onboarding gate (default)") { options[:check] = true }
      opts.on("--write", "scaffold/refresh the language, sync capability matrix and write the receipt") { options[:write] = true }
      opts.on("--dry-run", "stage --write in an overlay and validate without touching --root") { options[:dry_run] = true }
      opts.on("--require-receipt", "fail when the onboarding receipt is missing") { options[:require_receipt] = true }
      opts.on("--no-receipt", "skip writing the onboarding receipt (with --write)") { options[:no_receipt] = true }
      opts.on("--build-corpus", "build corpus/corpus.json from corpus/cases.json with the reference engine") { options[:build_corpus] = true }
      opts.on("--artifacts-dir DIR", "compiled artifacts directory for corpus token checks") { |value| options[:artifacts_dir] = value }
      opts.on("--semalume-bin PATH", "semalume-rs binary (tailor/tokenize)") { |value| options[:semalume_bin] = value }
      opts.on("--semalume-ruby DIR", "semalume-ruby checkout (compile artifacts for --build-corpus)") { |value| options[:semalume_ruby] = value }
      opts.on("--deep-grammar FILE", "canonical deep PARG grammar (parser profile tailor/check)") { |value| options[:deep_grammar] = value }
      opts.on("--parsanol DIR", "parsanol/grammars checkout (deep grammar lookup for projection checks)") { |value| options[:parsanol] = value }
      opts.on("--json", "print the check report as JSON") { options[:json] = true }
      opts.on("--profile PROFILE", "grammar profile (tokenizer or parser)") { |value| options[:profile] = value }
      opts.on("--title TITLE") { |value| options[:title] = value }
      opts.on("--description TEXT") { |value| options[:description] = value }
      opts.on("--version VERSION") { |value| options[:version] = value }
      opts.on("--alias NAME") { |value| (options[:aliases] ||= []) << value }
      opts.on("--filename GLOB") { |value| (options[:filenames] ||= []) << value }
      opts.on("--mimetype TYPE") { |value| (options[:mimetypes] ||= []) << value }
      opts.on("--tag TAG") { |value| (options[:tags] ||= []) << value }
      opts.on("--grammar-entry ENTRY", "grammar entry name (default main)") { |value| options[:grammar_entry] = value }
      opts.on("--default-entry ENTRY") { |value| options[:default_entry] = value }
      opts.on("--upstream NAME") { |value| options[:upstream] = value }
      opts.on("--upstream-version VERSION") { |value| options[:upstream_version] = value }
      opts.on("--upstream-class CLASS") { |value| options[:upstream_class] = value }
      opts.on("--upstream-file FILE") { |value| options[:upstream_file] = value }
      opts.on("--upstream-tag TAG") { |value| options[:upstream_tag] = value }
      opts.on("--upstream-checksum SHA") { |value| options[:upstream_checksum] = value }
      opts.on("--license LICENSES", "comma-separated SPDX license ids") { |value| options[:license] = value }
      opts.on("--attribution TEXT") { |value| options[:attribution] = value }
      opts.on("--[no-]pygments-notice") { |value| options[:pygments_notice] = value }
      opts.on("--ported-by NAME") { |value| options[:ported_by] = value }
      opts.on("--ported-at DATE", "YYYY-MM-DD") { |value| options[:ported_at] = value }
      opts.on("--deviation TEXT", "documented deviation (repeatable)") { |value| (options[:deviations] ||= []) << value }
      opts.on("--grammar FILE", "grammar source file (tokenizer lite grammar / parser derived grammar)") { |value| options[:grammar] = value }
      opts.on("--grammar-commit SHA", "parsanol/grammars commit pin") { |value| options[:grammar_commit] = value }
      opts.on("--grammar-branch NAME") { |value| options[:grammar_branch] = value }
      opts.on("--grammar-path PATH") { |value| options[:grammar_path] = value }
      opts.on("--grammar-sha256 SHA") { |value| options[:grammar_sha256] = value }
      opts.on("--smls FILE", "appearance bindings source") { |value| options[:smls] = value }
      opts.on("--cases FILE", "corpus seed cases JSON") { |value| options[:cases] = value }
      opts.on("--corpus FILE", "golden corpus JSON") { |value| options[:corpus] = value }
    end
    parser.parse!(argv)
    raise "unknown arguments: #{argv.join(' ')}" unless argv.empty?

    root = File.expand_path(options[:root])
    if options[:dry_run]
      ids = options[:languages].uniq
      raise "--dry-run requires a single --language" unless ids.length == 1

      return dry_run_flow(root, ids.first, options)
    end

    if options[:write]
      ids = options[:languages].uniq
      raise "--write requires a single --language" unless ids.length == 1

      return write_flow(root, ids.first, options)
    end

    options[:check] = true
    ids = options[:languages].uniq
    if options[:all]
      ids = language_ids(root)
      raise "no languages found under #{root}/languages" if ids.empty?
    end
    raise "no language selected (use --language ID or --all)" if ids.empty?

    results = run_checks(root, ids, options)
    if options[:json]
      puts JSON.pretty_generate(results.map { |result| result.reject { |key, _value| key == "manifest" } })
      results.any? { |result| !result["errors"].empty? } ? 1 : 0
    else
      print_check_results(results, options, root)
    end
  rescue OptionParser::ParseError, RuntimeError => e
    warn "error: #{e.message}"
    1
  end
end

exit(Onboarding.main(ARGV)) if $PROGRAM_NAME == __FILE__
