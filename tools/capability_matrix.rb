#!/usr/bin/env ruby
# frozen_string_literal: true

# Language capability matrix, derived semantic-depth tier, and manifest claim
# gate (semalume/grammars#209).
#
# Every capability is derived from committed sources, manifests and
# conformance receipts — never declared by hand:
#
#   highlighting        corpus/corpus.json + compiled semantics source present
#   parser              grammar_source.profile == "parser" (deep-grammar
#                       projection, lossless CST) with a projection block
#   semantic_overlay    <id>.smlo + corpus/navigation-cases.json + static
#                       validation + a passing navigation-conformance receipt
#                       entry covering the fixture cases
#   semantic_lint       <id>.smll + corpus/semantic-cases.json + static
#                       validation + a passing semantic-lint conformance
#                       receipt entry covering every fixture case
#   diagnostics         syntax diagnostics from the compiled grammar
#   navigation          LSP/SMP navigation; generic token/role behavior
#                       unless a semantic overlay is available
#   recovery            declared in the language manifest (syntax recovery)
#   embedded_languages  embed/delegate/literate declarations in <id>.smls
#   formatting          formatting/<id>.smlf with a passing per-language
#                       format-conformance receipt (model + corpus checks)
#
# Derived tier:
#   semantic  deep parser profile + validated semantic-lint profile
#   lint      semantic-lint profile without a deep parser profile
#   parser    deep parser profile without a semantic-lint profile
#   tokenizer neither
#
# The priority language set (mapping/priority-languages.json) is the curated
# top-50 target whose coverage is reported in counts.priority. Per-language
# blockers for deferred priority capabilities come from
# mapping/semantic-depth-blockers.json and are validated against the derived
# capability status: every deferred priority capability must name a matching
# blocker code, and a blocker must be removed once its capability is available.
#
# Usage:
#   ruby tools/capability_matrix.rb --write            # write the receipt
#   ruby tools/capability_matrix.rb --check            # gate manifests + receipt
#   ruby tools/capability_matrix.rb --write-manifests  # sync manifest claims
#   ruby tools/capability_matrix.rb                    # print the matrix JSON

require "digest"
require "json"
require "optparse"

require_relative "lib/canonical_json"
require_relative "lib/data_support"
require_relative "compile_semantic_lint"
require_relative "compile_semantic_overlay"
require_relative "semantic_lint_conformance"
require_relative "semantic_overlay_conformance"

module CapabilityMatrix
  ROOT = File.expand_path("..", __dir__)
  RECEIPT_PATH = "receipts/language-capability-matrix.json"
  PRIORITY_PATH = "mapping/priority-languages.json"
  BLOCKERS_PATH = "mapping/semantic-depth-blockers.json"
  SEMANTIC_LINT_RECEIPT = "receipts/semantic-lint-conformance.json"
  NAVIGATION_RECEIPT = "receipts/navigation-conformance.json"
  FORMAT_RECEIPT = "receipts/format-conformance.json"
  BLOCKABLE_CAPABILITIES = %w[parser semantic_lint semantic_overlay].freeze

  CAPABILITY_KEYS = %w[
    highlighting parser semantic_overlay semantic_lint diagnostics navigation
    recovery embedded_languages formatting
  ].freeze
  STATUSES = %w[available deferred not-applicable].freeze
  TIERS = %w[tokenizer parser lint semantic].freeze
  TIER_DEFINITIONS = {
    "tokenizer" => "Tokenizer profile only: highlighting from the lite grammar; no deep parser profile and no semantic-lint profile.",
    "parser" => "Deep parser profile (lossless CST from the tailored deep grammar) without a semantic-lint profile.",
    "lint" => "Semantic-lint profile over a tokenizer grammar: source-grounded semantic diagnostics without a deep parser profile.",
    "semantic" => "Deep parser profile plus a validated semantic-lint profile with conformance fixtures."
  }.freeze
  EMBEDDED_CONSTRUCTS = %w[embed delegate literate].freeze

  module_function

  def sha256(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def schema_dir_for(root)
    local = File.join(root, "schema")
    File.directory?(local) ? local : Semalume::DataSupport.default_schema_dir
  end

  def render(object)
    JSON.pretty_generate(object) + "\n"
  end

  def language_ids(root)
    languages = File.join(root, "languages")
    return [] unless File.directory?(languages)

    Dir.children(languages).sort.select do |id|
      File.directory?(File.join(languages, id)) && File.file?(File.join(languages, id, "manifest.json"))
    end
  end

  # ------------------------------------------------------------------
  # Source-derived capability evidence
  # ------------------------------------------------------------------

  def load_priority(root, schema_dir)
    path = File.join(root, PRIORITY_PATH)
    return [{}, { "tier_target" => "semantic" }, ["#{PRIORITY_PATH}: file not found"]] unless File.file?(path)

    data = Semalume::DataSupport.load_json(path)
    errors = Semalume::DataSupport.schema_errors(data, File.join(schema_dir, "priority-languages.schema.json"))
      .map { |error| "#{PRIORITY_PATH}: #{error}" }
    seen = {}
    map = {}
    Array(data["languages"]).each do |entry|
      id = entry["id"].to_s
      errors << "#{PRIORITY_PATH}: duplicate language #{id}" if seen.key?(id)
      seen[id] = true
      map[id] = entry
    end
    [map, { "tier_target" => data["tier_target"] }, errors]
  end

  def load_blockers(root, schema_dir, priority)
    path = File.join(root, BLOCKERS_PATH)
    return [{}, [], {}, ["#{BLOCKERS_PATH}: file not found"]] unless File.file?(path)

    data = Semalume::DataSupport.load_json(path)
    errors = Semalume::DataSupport.schema_errors(data, File.join(schema_dir, "semantic-depth-blockers.schema.json"))
      .map { |error| "#{BLOCKERS_PATH}: #{error}" }
    catalogue = data["blocker_catalogue"].is_a?(Hash) ? data["blocker_catalogue"] : {}
    defaults = Array(data["defaults"]).map(&:to_s)
    languages = data["languages"].is_a?(Hash) ? data["languages"] : {}
    defaults.each do |code|
      errors << "#{BLOCKERS_PATH}: default blocker #{code.inspect} is not in blocker_catalogue" unless catalogue.key?(code)
    end
    errors << "#{BLOCKERS_PATH}: duplicate default blocker #{defaults.inspect}" unless defaults.uniq == defaults
    languages.each do |id, entry|
      errors << "#{BLOCKERS_PATH}: language #{id} is not in #{PRIORITY_PATH}" unless priority.key?(id)
      codes = entry.is_a?(Hash) ? Array(entry["blockers"]) : []
      codes.each do |code|
        errors << "#{BLOCKERS_PATH}: #{id}: blocker #{code.inspect} is not in blocker_catalogue" unless catalogue.key?(code)
      end
    end
    [catalogue, defaults, languages, errors]
  end

  def embedded_constructs(source)
    found = EMBEDDED_CONSTRUCTS.select do |construct|
      source.each_line.any? { |line| line.sub(/#.*/, "").match?(/^\s*#{construct}\b/) }
    end
    found
  end

  def load_format_receipt(root)
    path = File.join(root, FORMAT_RECEIPT)
    return [{}, []] unless File.file?(path)

    receipt = Semalume::DataSupport.load_json(path)
    errors = []
    unless receipt["kind"] == "semalume.format-conformance-receipt"
      errors << "#{FORMAT_RECEIPT}: kind mismatch"
    end
    by_lang = {}
    Array(receipt["results"]).each do |result|
      name = result["name"].to_s
      lang = name.split("/", 2).first.to_s
      next if lang.empty? || !name.include?("/")

      bucket = (by_lang[lang] ||= { "checks" => 0, "passed" => 0, "failed" => false })
      bucket["checks"] += 1
      bucket["passed"] += 1 if result["passed"] == true
    end
    by_lang.each_value do |bucket|
      bucket["failed"] = true unless bucket["checks"] == bucket["passed"]
    end
    Array(receipt["failures"]).each do |failure|
      lang = failure.to_s.split("/", 2).first.to_s
      by_lang[lang]["failed"] = true if by_lang.key?(lang)
    end
    [by_lang, errors]
  end

  def load_semantic_lint_receipt(root)
    path = File.join(root, SEMANTIC_LINT_RECEIPT)
    return [{}, []] unless File.file?(path)

    receipt = Semalume::DataSupport.load_json(path)
    errors = []
    unless receipt["kind"] == "semalume.semantic-lint-conformance-receipt"
      errors << "#{SEMANTIC_LINT_RECEIPT}: kind mismatch"
    end
    entries = {}
    if receipt["languages"].is_a?(Array)
      receipt["languages"].each do |entry|
        lang = entry["language"].to_s
        errors << "#{SEMANTIC_LINT_RECEIPT}: duplicate language #{lang}" if entries.key?(lang)
        entries[lang] = entry
      end
    elsif receipt["language"].is_a?(String)
      entries[receipt["language"]] = receipt
    else
      errors << "#{SEMANTIC_LINT_RECEIPT}: missing language/languages"
    end
    [entries, errors]
  end

  def load_navigation_receipt(root)
    path = File.join(root, NAVIGATION_RECEIPT)
    return [{}, []] unless File.file?(path)

    receipt = Semalume::DataSupport.load_json(path)
    errors = []
    unless receipt["kind"] == "semalume.navigation-conformance-receipt"
      errors << "#{NAVIGATION_RECEIPT}: kind mismatch"
    end
    entries = {}
    if receipt["languages"].is_a?(Array)
      receipt["languages"].each do |entry|
        lang = entry["language"].to_s
        errors << "#{NAVIGATION_RECEIPT}: duplicate language #{lang}" if entries.key?(lang)
        entries[lang] = entry
      end
    elsif receipt["language"].is_a?(String)
      entries[receipt["language"]] = receipt
    else
      errors << "#{NAVIGATION_RECEIPT}: missing language/languages"
    end
    [entries, errors]
  end

  def validate_overlay_source(lang_dir, id)
    path = File.join(lang_dir, "#{id}.smlo")
    source = SemanticOverlayCompiler.load_source(path)
    errors = []
    errors << "#{id}: semantic_overlay: overlay source has no overlay payload" unless source["overlay"].is_a?(Hash)
    [source, errors]
  rescue SemanticOverlayCompiler::Error => e
    [nil, ["#{id}: semantic_overlay: #{e.message}"]]
  end

  def load_navigation_cases(lang_dir, id)
    path = File.join(lang_dir, "corpus", "navigation-cases.json")
    return [nil, ["#{id}: semantic_overlay: missing corpus/navigation-cases.json"]] unless File.file?(path)

    cases = Semalume::DataSupport.load_json(path)
    errors = SemanticOverlayConformance.validate_cases(cases, id)
      .map { |error| "#{id}: semantic_overlay: #{error}" }
    [cases, errors]
  end

  def validate_navigation_entry(entry, id, cases)
    errors = []
    if entry.nil?
      return ["#{id}: semantic_overlay: missing #{NAVIGATION_RECEIPT} entry (run tools/semantic_overlay_conformance.rb --all)"]
    end

    errors << "#{id}: semantic_overlay: conformance overlay mismatch" unless entry["overlay"] == "#{id}.smlo"
    checks = entry["checks"].to_i
    passed = entry["passed"].to_i
    errors << "#{id}: semantic_overlay: conformance failures present" unless Array(entry["failures"]).empty?
    errors << "#{id}: semantic_overlay: conformance #{passed}/#{checks} passed" unless checks.positive? && checks == passed
    results = Array(entry["results"])
    errors << "#{id}: semantic_overlay: conformance result count mismatch" unless results.length == checks
    by_name = {}
    results.each { |result| by_name[result["name"].to_s] = result["passed"] == true }
    expected = [
      "compiled overlay passes static validation",
      "fixture cases reference #{id} overlay",
      "fixture cases cover definition navigation",
      "fixture cases pass navigation schema checks",
      "compiled grammar and semantics present",
      "compiled overlay artifact matches source and package",
      "smp semanticOverlay capability advertised",
      "lsp initialize serverInfo"
    ]
    Array(cases && cases["cases"]).each do |test_case|
      name = test_case["name"].to_s
      expected << "smp open #{name}"
      expected << "smp workspaceSymbols #{name}"
      expected << "smp definition #{name}"
      expected << "smp references #{name}"
      expected << "smp rename #{name}"
      expected << "lsp documentSymbol #{name}"
      expected << "lsp workspace/symbol #{name}"
      expected << "lsp definition #{name}"
      expected << "lsp references #{name}"
      expected << "lsp rename #{name}"
    end
    expected.each do |name|
      if !by_name.key?(name)
        errors << "#{id}: semantic_overlay: conformance missing check #{name.inspect}"
      elsif !by_name[name]
        errors << "#{id}: semantic_overlay: conformance check failed #{name.inspect}"
      end
    end
    errors
  end

  def load_semantic_cases(lang_dir, id)
    path = File.join(lang_dir, "corpus", "semantic-cases.json")
    return [nil, ["#{id}: semantic_lint: missing corpus/semantic-cases.json"]] unless File.file?(path)

    cases = Semalume::DataSupport.load_json(path)
    errors = []
    unless cases["kind"] == "semalume.semantic-lint-cases"
      errors << "#{id}: semantic_lint: fixture kind mismatch"
    end
    errors << "#{id}: semantic_lint: fixture language mismatch" unless cases["language"] == id
    errors << "#{id}: semantic_lint: fixture profile mismatch" unless cases["profile"] == "#{id}.smll"
    list = Array(cases["cases"])
    errors << "#{id}: semantic_lint: no fixture cases" if list.empty?
    if list.any? { |test_case| test_case["name"].to_s.empty? || test_case["input"].nil? || !test_case["expect"].is_a?(Array) }
      errors << "#{id}: semantic_lint: malformed fixture case"
    end
    errors << "#{id}: semantic_lint: fixtures need a clean case" unless list.any? { |test_case| Array(test_case["expect"]).empty? }
    errors << "#{id}: semantic_lint: fixtures need an error case" unless list.any? { |test_case| Array(test_case["expect"]).any? }
    [cases, errors]
  end

  def validate_semantic_lint_source(lang_dir, id, manifest)
    smll_path = File.join(lang_dir, "#{id}.smll")
    text = File.read(smll_path)
    artifact = SemanticLintCompiler.compile(text, source_path: smll_path)
    # Source validation is independent of manifest sync: evaluate the static
    # checks against the current source hash so --write-manifests can repair
    # a stale manifest artifacts.semantic_lint entry.
    effective_manifest = JSON.parse(JSON.generate(manifest))
    effective_manifest["artifacts"] = (effective_manifest["artifacts"] || {}).merge(
      "semantic_lint" => { "path" => "#{id}.smll", "source_hash" => sha256(text) }
    )
    errors = SemanticLintConformance.validate_artifact_static(artifact, text, effective_manifest, id)
      .map { |error| "#{id}: semantic_lint: #{error}" }
    [artifact, errors]
  rescue StandardError => e
    [nil, ["#{id}: semantic_lint: #{e.message}"]]
  end

  def validate_conformance_entry(entry, id, cases)
    errors = []
    if entry.nil?
      return ["#{id}: semantic_lint: missing #{SEMANTIC_LINT_RECEIPT} entry (run tools/semantic_lint_conformance.rb --all)"]
    end

    errors << "#{id}: semantic_lint: conformance profile mismatch" unless entry["profile"] == "#{id}.smll"
    checks = entry["checks"].to_i
    passed = entry["passed"].to_i
    errors << "#{id}: semantic_lint: conformance failures present" unless Array(entry["failures"]).empty?
    errors << "#{id}: semantic_lint: conformance #{passed}/#{checks} passed" unless checks.positive? && checks == passed
    results = Array(entry["results"])
    errors << "#{id}: semantic_lint: conformance result count mismatch" unless results.length == checks
    by_name = {}
    results.each { |result| by_name[result["name"].to_s] = result["passed"] == true }
    expected = [
      "compiled profile passes static validation",
      "fixture cases reference #{id} profile",
      "fixture cases include clean and error families",
      "compiled grammar and semantics present",
      "smp semanticLint capability advertised",
      "smp model graph reports semantic lint profile"
    ]
    Array(cases && cases["cases"]).each do |test_case|
      name = test_case["name"].to_s
      expected << "cli #{name} diagnostics"
      expected << "lsp push #{name}"
      expected << "lsp pull #{name}"
      expected << "smp open #{name}"
      expected << "smp/diagnostics #{name}"
    end
    expected.each do |name|
      if !by_name.key?(name)
        errors << "#{id}: semantic_lint: conformance missing check #{name.inspect}"
      elsif !by_name[name]
        errors << "#{id}: semantic_lint: conformance check failed #{name.inspect}"
      end
    end
    errors
  end

  # ------------------------------------------------------------------
  # Derivation
  # ------------------------------------------------------------------

  def derive(root, schema_dir: nil)
    schema_dir ||= schema_dir_for(root)
    errors = []
    priority, priority_meta, priority_errors = load_priority(root, schema_dir)
    errors.concat(priority_errors)
    blocker_catalogue, blocker_defaults, blocker_languages, blocker_errors = load_blockers(root, schema_dir, priority)
    errors.concat(blocker_errors)
    format_by_lang, format_errors = load_format_receipt(root)
    errors.concat(format_errors)
    semantic_by_lang, semantic_errors = load_semantic_lint_receipt(root)
    errors.concat(semantic_errors)
    navigation_by_lang, navigation_errors = load_navigation_receipt(root)
    errors.concat(navigation_errors)

    ids = language_ids(root)
    known = ids.to_h { |id| [id, true] }
    priority.each_key do |id|
      errors << "#{PRIORITY_PATH}: language #{id} is not in the registry" unless known[id]
    end
    semantic_by_lang.each_key do |id|
      next if known[id] && File.file?(File.join(root, "languages", id, "#{id}.smll"))

      errors << "#{SEMANTIC_LINT_RECEIPT}: entry for #{id} has no languages/#{id}/#{id}.smll"
    end
    navigation_by_lang.each_key do |id|
      next if known[id] && File.file?(File.join(root, "languages", id, "#{id}.smlo"))

      errors << "#{NAVIGATION_RECEIPT}: entry for #{id} has no languages/#{id}/#{id}.smlo"
    end
    format_by_lang.each_key do |id|
      next if known[id]

      errors << "#{FORMAT_RECEIPT}: results for unknown language #{id}"
    end

    entries = ids.map do |id|
      lang_dir = File.join(root, "languages", id)
      manifest = Semalume::DataSupport.load_json(File.join(lang_dir, "manifest.json"))
      errors << "#{id}: manifest id mismatch" unless manifest["id"] == id

      grammar_source = manifest["grammar_source"].is_a?(Hash) ? manifest["grammar_source"] : {}
      profile = grammar_source["profile"].to_s
      errors << "#{id}: grammar_source.profile invalid (#{profile.inspect})" unless %w[tokenizer parser].include?(profile)
      parser_available = profile == "parser"
      projection_present = manifest["projection"].is_a?(Hash)
      errors << "#{id}: parser profile missing projection block" if parser_available && !projection_present
      errors << "#{id}: tokenizer profile has projection block" if !parser_available && manifest.key?("projection")

      corpus_present = File.file?(File.join(lang_dir, "corpus", "corpus.json"))
      errors << "#{id}: missing corpus/corpus.json" unless corpus_present
      semantics_artifact = manifest.dig("artifacts", "semantics", "path").to_s
      highlighting_available = corpus_present && !semantics_artifact.empty? && File.file?(File.join(lang_dir, semantics_artifact))

      smls_path = File.join(lang_dir, "#{id}.smls")
      constructs = File.file?(smls_path) ? embedded_constructs(File.read(smls_path)) : []
      embedded_available = !constructs.empty?

      format = format_by_lang[id]
      format_model_rel = "formatting/#{id}.smlf"
      format_model_exists = File.file?(File.join(root, format_model_rel))
      if format && !format_model_exists
        errors << "#{id}: #{FORMAT_RECEIPT} lists #{id} but #{format_model_rel} is missing"
      end
      formatting_available = !format.nil? && format["checks"].to_i.positive? &&
        format["passed"] == format["checks"] && !format["failed"] && format_model_exists

      smll_path = File.join(lang_dir, "#{id}.smll")
      lint_present = File.file?(smll_path)
      lint_status = lint_present ? "available" : "deferred"
      lint_evidence = nil
      if lint_present
        artifact, lint_errors = validate_semantic_lint_source(lang_dir, id, manifest)
        errors.concat(lint_errors)
        cases, case_errors = load_semantic_cases(lang_dir, id)
        errors.concat(case_errors)
        entry = semantic_by_lang[id]
        errors.concat(validate_conformance_entry(entry, id, cases))
        lint_evidence = {
          "profile" => "#{id}.smll",
          "rules" => artifact ? Array(artifact["rules"]).length : 0,
          "cases" => cases ? Array(cases["cases"]).length : 0,
          "checks" => entry ? entry["checks"].to_i : 0,
          "passed" => entry ? entry["passed"].to_i : 0
        }
      end

      overlay_present = File.file?(File.join(lang_dir, "#{id}.smlo"))
      overlay_source = nil
      overlay_cases = nil
      overlay_available = false
      overlay_evidence = nil
      navigation_entry = nil
      if overlay_present
        overlay_source, overlay_errors = validate_overlay_source(lang_dir, id)
        errors.concat(overlay_errors)
        cases_path = File.join(lang_dir, "corpus", "navigation-cases.json")
        if File.file?(cases_path)
          overlay_cases, case_errors = load_navigation_cases(lang_dir, id)
          errors.concat(case_errors)
          navigation_entry = navigation_by_lang[id]
          errors.concat(validate_navigation_entry(navigation_entry, id, overlay_cases))
          if overlay_source && overlay_cases && navigation_entry &&
             Array(navigation_entry["failures"]).empty? &&
             navigation_entry["checks"].to_i.positive? &&
             navigation_entry["passed"].to_i == navigation_entry["checks"].to_i
            overlay_available = true
          end
        elsif navigation_by_lang.key?(id)
          errors << "#{id}: semantic_overlay: #{NAVIGATION_RECEIPT} entry present without corpus/navigation-cases.json"
        end
      elsif navigation_by_lang.key?(id)
        errors << "#{NAVIGATION_RECEIPT}: entry for #{id} has no overlay source"
      end
      navigation_mode = overlay_available ? "overlay" : "generic"
      diagnostics = highlighting_available ? "available" : "deferred"
      recovery = manifest.dig("service_model", "capabilities", "recovery", "status").to_s
      recovery = "deferred" unless STATUSES.include?(recovery)

      capabilities = {
        "highlighting" => highlighting_available ? "available" : "deferred",
        "parser" => parser_available ? "available" : "deferred",
        "semantic_overlay" => overlay_available ? "available" : "deferred",
        "semantic_lint" => lint_status,
        "diagnostics" => diagnostics,
        "navigation" => highlighting_available ? "available" : "deferred",
        "recovery" => recovery,
        "embedded_languages" => embedded_available ? "available" : "not-applicable",
        "formatting" => formatting_available ? "available" : "deferred"
      }
      tier = if parser_available && lint_present
               "semantic"
             elsif lint_present
               "lint"
             elsif parser_available
               "parser"
             else
               "tokenizer"
             end

      evidence = {}
      if parser_available
        evidence["parser"] = {
          "profile" => "parser",
          "deep" => true,
          "projection" => projection_present
        }
      end
      evidence["semantic_lint"] = lint_evidence if lint_evidence
      if overlay_available && navigation_entry
        overlay = overlay_source["overlay"]
        overlay_evidence = {
          "overlay" => "#{id}.smlo",
          "scopes" => Array(overlay["scopes"]).length,
          "definition_roles" => Array(overlay["definition_roles"]).length,
          "reference_roles" => Array(overlay["reference_roles"]).length,
          "symbol_kinds" => (overlay["symbol_kinds"].is_a?(Hash) ? overlay["symbol_kinds"].length : 0),
          "selectors" => Array(overlay["selectors"]).length,
          "cases" => Array(overlay_cases["cases"]).length,
          "checks" => navigation_entry["checks"].to_i,
          "passed" => navigation_entry["passed"].to_i
        }
        evidence["semantic_overlay"] = overlay_evidence
      end
      if formatting_available
        evidence["formatting"] = {
          "model" => format_model_rel,
          "checks" => format["checks"].to_i
        }
      end
      evidence["embedded"] = { "constructs" => constructs } if embedded_available

      priority_entry = priority[id]
      priority_field = if priority_entry
                         {
                           "member" => true,
                           "group" => priority_entry["group"],
                           "target_tier" => priority_meta["tier_target"]
                         }
                       end
      blocker_codes = []
      blocker_note = nil
      if priority_entry
        blocker_entry = blocker_languages[id]
        blocker_codes = (blocker_defaults + (blocker_entry.is_a?(Hash) ? Array(blocker_entry["blockers"]) : [])).uniq
        blocker_note = blocker_entry["note"] if blocker_entry.is_a?(Hash)
        BLOCKABLE_CAPABILITIES.each do |capability|
          matching = blocker_codes.select do |code|
            catalogue_entry = blocker_catalogue[code]
            catalogue_entry.is_a?(Hash) && catalogue_entry["capability"] == capability
          end
          status = capabilities[capability]
          if status == "deferred" && matching.empty?
            errors << "#{id}: priority #{capability} is deferred but has no matching blocker in #{BLOCKERS_PATH}"
          elsif status != "deferred" && !matching.empty?
            errors << "#{id}: priority #{capability} is #{status} but blocker(s) remain in #{BLOCKERS_PATH}: #{matching.join(', ')}"
          end
        end
      end

      entry = {
        "id" => id,
        "tier" => tier,
        "priority" => priority_field,
        "grammar_profile" => parser_available ? "parser" : "tokenizer",
        "navigation_mode" => navigation_mode,
        "capabilities" => capabilities,
        "evidence" => evidence
      }
      unless blocker_codes.empty?
        entry["blockers"] = blocker_codes
        entry["blocker_note"] = blocker_note if blocker_note
      end
      entry["manifest"] = manifest
      entry
    end

    counts = build_counts(entries, priority, priority_meta)
    matrix = {
      "kind" => "semalume.capability-matrix",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/capability_matrix.rb",
      "source" => {
        "registry" => "languages/",
        "priority" => PRIORITY_PATH,
        "blockers" => BLOCKERS_PATH,
        "semantic_lint_receipt" => SEMANTIC_LINT_RECEIPT,
        "navigation_receipt" => NAVIGATION_RECEIPT,
        "format_conformance_receipt" => FORMAT_RECEIPT
      },
      "capability_keys" => CAPABILITY_KEYS,
      "tier_definitions" => TIER_DEFINITIONS,
      "blocker_catalogue" => blocker_catalogue,
      "blocker_defaults" => blocker_defaults,
      "counts" => counts,
      "languages" => entries.map { |entry| entry.reject { |key, _value| key == "manifest" } }
    }
    [matrix, entries, errors]
  end

  def build_counts(entries, priority, priority_meta)
    tier_counts = TIERS.to_h { |tier| [tier, 0] }
    capability_counts = CAPABILITY_KEYS.to_h { |key| [key, STATUSES.to_h { |status| [status, 0] }] }
    priority_tiers = TIERS.to_h { |tier| [tier, 0] }
    priority_caps = CAPABILITY_KEYS.to_h { |key| [key, STATUSES.to_h { |status| [status, 0] }] }
    target_met = 0
    target_tier = priority_meta["tier_target"]
    blockers_by_code = Hash.new(0)
    blocked_languages = 0
    entries.each do |entry|
      tier_counts[entry["tier"]] += 1
      CAPABILITY_KEYS.each { |key| capability_counts[key][entry["capabilities"][key]] += 1 }
      next if entry["priority"].nil?

      priority_tiers[entry["tier"]] += 1
      target_met += 1 if entry["tier"] == target_tier
      CAPABILITY_KEYS.each { |key| priority_caps[key][entry["capabilities"][key]] += 1 }
      codes = Array(entry["blockers"])
      blocked_languages += 1 unless codes.empty?
      codes.each { |code| blockers_by_code[code] += 1 }
    end
    {
      "languages" => entries.length,
      "tiers" => tier_counts,
      "capabilities" => capability_counts,
      "priority" => {
        "total" => priority.length,
        "tier_target" => target_tier,
        "tiers" => priority_tiers,
        "target_met" => target_met,
        "capabilities" => priority_caps,
        "blocked_languages" => blocked_languages,
        "blockers_by_code" => blockers_by_code.sort.to_h
      }
    }
  end

  # ------------------------------------------------------------------
  # Manifest claim expectations and validation
  # ------------------------------------------------------------------

  def expected_claims(entry)
    caps = entry["capabilities"]
    navigation_component = entry["navigation_mode"] == "overlay" ? "lsp+smp:overlay" : "lsp+smp:generic"
    {
      "parser" => caps["parser"] == "available" ? { "status" => "available", "component" => "parser" } : { "status" => "deferred" },
      "semantic_overlay" => caps["semantic_overlay"] == "available" ? { "status" => "available", "component" => "semantic_overlay" } : { "status" => "deferred" },
      "semantic_lint" => caps["semantic_lint"] == "available" ? { "status" => "available", "component" => "semantic_lint" } : { "status" => "deferred" },
      "navigation" => caps["navigation"] == "available" ? { "status" => "available", "component" => navigation_component } : { "status" => "deferred" },
      "embedded_languages" => caps["embedded_languages"] == "available" ? { "status" => "available", "component" => "syntax+classification" } : { "status" => "not-applicable" },
      "formatting" => caps["formatting"] == "available" ? { "status" => "available", "component" => "formatting" } : { "status" => "deferred" }
    }
  end

  def validate_claims(entry, root)
    id = entry["id"]
    manifest = entry["manifest"]
    errors = []
    caps = entry["capabilities"]
    manifest_caps = manifest.dig("service_model", "capabilities")
    unless manifest_caps.is_a?(Hash)
      return ["#{id}: manifest service_model.capabilities missing"]
    end

    %w[highlighting semantic_tokens diagnostics recovery].each do |key|
      value = manifest_caps[key]
      unless value.is_a?(Hash) && STATUSES.include?(value["status"])
        errors << "#{id}: manifest capability #{key} missing or invalid"
      end
    end
    if manifest_caps.dig("highlighting", "status") != "available"
      errors << "#{id}: manifest capability highlighting must be available"
    elsif caps["highlighting"] != "available"
      errors << "#{id}: manifest capability highlighting is available but derived status is #{caps['highlighting'].inspect}"
    end
    if manifest_caps.dig("diagnostics", "status") != caps["diagnostics"]
      errors << "#{id}: manifest capability diagnostics is #{manifest_caps.dig('diagnostics', 'status').inspect}, expected #{caps['diagnostics'].inspect}"
    end

    expected_claims(entry).each do |key, expected|
      actual = manifest_caps[key]
      actual_status = actual.is_a?(Hash) ? actual["status"] : nil
      actual_component = actual.is_a?(Hash) ? actual["component"] : nil
      next if actual_status == expected["status"] && actual_component == expected["component"]

      errors << "#{id}: manifest capability #{key} is status=#{actual_status.inspect} component=#{actual_component.inspect}, " \
                "expected status=#{expected['status'].inspect} component=#{expected['component'].inspect} " \
                "(run ruby tools/capability_matrix.rb --write-manifests)"
    end

    if manifest["capability_tier"] != entry["tier"]
      errors << "#{id}: manifest capability_tier is #{manifest['capability_tier'].inspect}, expected #{entry['tier'].inspect} " \
                "(run ruby tools/capability_matrix.rb --write-manifests)"
    end

    # Semantic-lint artifact hash and component are derived facts too.
    if caps["semantic_lint"] == "available"
      manifest_lint = manifest.dig("artifacts", "semantic_lint")
      if manifest_lint.nil?
        errors << "#{id}: manifest artifacts.semantic_lint missing (run --write-manifests)"
      elsif manifest_lint["path"] != "#{id}.smll"
        errors << "#{id}: manifest artifacts.semantic_lint path is #{manifest_lint['path'].inspect}, expected #{id}.smll"
      end
      components = Array(manifest.dig("service_model", "components"))
      unless components.any? { |component| component["name"] == "semantic_lint" && Array(component["capabilities"]).include?("diagnostics") }
        errors << "#{id}: manifest service_model.components missing semantic_lint component (run --write-manifests)"
      end
    else
      errors << "#{id}: manifest artifacts.semantic_lint present without #{id}.smll (run --write-manifests)" if manifest.dig("artifacts", "semantic_lint")
      components = Array(manifest.dig("service_model", "components"))
      if components.any? { |component| component["name"] == "semantic_lint" }
        errors << "#{id}: manifest semantic_lint component present without #{id}.smll (run --write-manifests)"
      end
    end

    # Semantic-overlay artifact/compat component are derived facts too.
    overlay_source = File.join(root, "languages", id, "#{id}.smlo")
    manifest_overlay = manifest.dig("artifacts", "semantic_overlay")
    components = Array(manifest.dig("service_model", "components"))
    if File.file?(overlay_source)
      if manifest_overlay.nil?
        errors << "#{id}: manifest artifacts.semantic_overlay missing (run --write-manifests)"
      elsif manifest_overlay["path"] != "#{id}.smlo"
        errors << "#{id}: manifest artifacts.semantic_overlay path is #{manifest_overlay['path'].inspect}, expected #{id}.smlo"
      end
    elsif manifest_overlay
      errors << "#{id}: manifest artifacts.semantic_overlay present without #{id}.smlo (run --write-manifests)"
    end
    if caps["semantic_overlay"] == "available"
      unless components.any? { |component| component["name"] == "semantic_overlay" && Array(component["capabilities"]).include?("navigation") }
        errors << "#{id}: manifest service_model.components missing semantic_overlay component (run --write-manifests)"
      end
    elsif components.any? { |component| component["name"] == "semantic_overlay" }
      errors << "#{id}: manifest semantic_overlay component present without overlay navigation conformance (run --write-manifests)"
    end
    errors
  end

  def validate_manifest_artifact_hash(entry, root)
    id = entry["id"]
    errors = []
    if entry["capabilities"]["semantic_lint"] == "available"
      smll_path = File.join(root, "languages", id, "#{id}.smll")
      expected_hash = sha256(File.read(smll_path))
      manifest_lint = entry["manifest"].dig("artifacts", "semantic_lint") || {}
      if manifest_lint["source_hash"] != expected_hash
        errors << "#{id}: manifest artifacts.semantic_lint.source_hash is stale " \
                  "(expected #{expected_hash}, got #{manifest_lint['source_hash'].inspect}; run --write-manifests)"
      end
    end
    overlay_path = File.join(root, "languages", id, "#{id}.smlo")
    manifest_overlay = entry["manifest"].dig("artifacts", "semantic_overlay")
    if manifest_overlay || File.file?(overlay_path)
      if File.file?(overlay_path)
        expected_hash = sha256(File.read(overlay_path))
        if manifest_overlay.nil? || manifest_overlay["source_hash"] != expected_hash
          errors << "#{id}: manifest artifacts.semantic_overlay.source_hash is stale " \
                    "(expected #{expected_hash}, got #{manifest_overlay && manifest_overlay['source_hash'].inspect}; run --write-manifests)"
        end
      else
        errors << "#{id}: manifest artifacts.semantic_overlay lists #{id}.smlo but the file is missing"
      end
    end
    errors
  end

  def validate(root, schema_dir: nil)
    schema_dir ||= schema_dir_for(root)
    matrix, entries, errors = derive(root, schema_dir: schema_dir)
    ids = language_ids(root)
    dirs = Dir.children(File.join(root, "languages")).sort.select { |id| File.directory?(File.join(root, "languages", id)) }
    (dirs - ids).each do |id|
      next unless File.file?(File.join(root, "languages", id, "#{id}.smll"))

      errors << "#{id}: #{id}.smll present without manifest.json"
    end

    entries.each do |entry|
      id = entry["id"]
      manifest = entry["manifest"]
      schema_errors = Semalume::DataSupport.schema_errors(
        manifest, File.join(schema_dir, "language-manifest.schema.json")
      )
      errors.concat(schema_errors.map { |error| "#{id}: manifest schema: #{error}" })
      errors.concat(validate_claims(entry, root))
      errors.concat(validate_manifest_artifact_hash(entry, root))
    end

    receipt_errors = Semalume::DataSupport.schema_errors(
      matrix, File.join(schema_dir, "capability-matrix.schema.json")
    )
    errors.concat(receipt_errors.map { |error| "capability matrix schema: #{error}" })
    [matrix, entries, errors]
  end

  # ------------------------------------------------------------------
  # Manifest syncing
  # ------------------------------------------------------------------

  def sync_manifest(entry, root)
    manifest = entry["manifest"]
    id = entry["id"]
    changed = false

    caps = manifest.dig("service_model", "capabilities")
    unless caps.is_a?(Hash)
      caps = {}
      manifest["service_model"] ||= {}
      manifest["service_model"]["capabilities"] = caps
      changed = true
    end
    expected = expected_claims(entry)
    new_caps = {}
    existing_keys = caps.keys
    if existing_keys.include?("highlighting")
      existing_keys.each do |key|
        case key
        when "highlighting"
          new_caps[key] = caps[key]
          new_caps["parser"] = expected["parser"]
          new_caps["semantic_overlay"] = expected["semantic_overlay"]
          new_caps["semantic_lint"] = expected["semantic_lint"]
        when "parser", "semantic_overlay", "semantic_lint"
          # emitted after highlighting
        when "diagnostics"
          new_caps[key] = caps[key]
          new_caps["navigation"] = expected["navigation"]
        when "navigation"
          # emitted after diagnostics
        when "embedded_languages", "formatting"
          new_caps[key] = expected[key]
        else
          new_caps[key] = caps[key]
        end
      end
    else
      new_caps = caps.merge(expected)
    end
    %w[highlighting parser semantic_overlay semantic_lint semantic_tokens diagnostics navigation recovery embedded_languages formatting].each do |key|
      new_caps[key] ||= if expected.key?(key)
                          expected[key]
                        elsif key == "highlighting" || key == "diagnostics"
                          { "status" => entry["capabilities"][key] }
                        elsif key == "recovery"
                          { "status" => entry["capabilities"]["recovery"] }
                        elsif key == "semantic_tokens"
                          { "status" => "deferred" }
                        end
    end
    if new_caps != caps
      manifest["service_model"]["capabilities"] = new_caps
      changed = true
    end

    smll_rel = "#{id}.smll"
    smll_path = File.join(root, "languages", id, smll_rel)
    overlay_rel = "#{id}.smlo"
    overlay_path = File.join(root, "languages", id, overlay_rel)
    artifacts = manifest["artifacts"].is_a?(Hash) ? manifest["artifacts"] : {}
    expected_artifacts = {}
    if File.file?(smll_path)
      expected_artifacts["semantic_lint"] = { "path" => smll_rel, "source_hash" => sha256(File.read(smll_path)) }
    end
    if File.file?(overlay_path)
      expected_artifacts["semantic_overlay"] = { "path" => overlay_rel, "source_hash" => sha256(File.read(overlay_path)) }
    end
    if %w[semantic_lint semantic_overlay].any? { |key| artifacts[key] != expected_artifacts[key] }
      new_artifacts = {}
      inserted = false
      artifacts.each do |key, value|
        next if %w[semantic_lint semantic_overlay].include?(key)

        new_artifacts[key] = value
        next unless key == "semantics"

        %w[semantic_lint semantic_overlay].each do |derived|
          next unless expected_artifacts.key?(derived)

          new_artifacts[derived] = expected_artifacts[derived]
        end
        inserted = true
      end
      unless inserted
        %w[semantic_lint semantic_overlay].each do |derived|
          new_artifacts[derived] = expected_artifacts[derived] if expected_artifacts.key?(derived)
        end
      end
      manifest["artifacts"] = new_artifacts
      changed = true
    end

    components = Array(manifest.dig("service_model", "components"))
    if entry["capabilities"]["semantic_lint"] == "available"
      unless components.any? { |component| component["name"] == "semantic_lint" }
        manifest["service_model"]["components"] = components + [
          { "name" => "semantic_lint", "version" => "1.0.0", "capabilities" => ["diagnostics"] }
        ]
        changed = true
      end
    else
      filtered = components.reject { |component| component["name"] == "semantic_lint" }
      if filtered.length != components.length
        manifest["service_model"]["components"] = filtered
        changed = true
      end
    end

    components = Array(manifest.dig("service_model", "components"))
    if entry["capabilities"]["semantic_overlay"] == "available"
      unless components.any? { |component| component["name"] == "semantic_overlay" }
        manifest["service_model"]["components"] = components + [
          { "name" => "semantic_overlay", "version" => "1.0.0", "capabilities" => ["navigation"] }
        ]
        changed = true
      end
    else
      filtered = components.reject { |component| component["name"] == "semantic_overlay" }
      if filtered.length != components.length
        manifest["service_model"]["components"] = filtered
        changed = true
      end
    end

    if manifest["capability_tier"] != entry["tier"]
      updated = {}
      inserted = false
      manifest.each do |key, value|
        if key == "capability_tier"
          updated[key] = entry["tier"]
          inserted = true
          next
        end
        updated[key] = value
        next unless key == "vocabulary_version"

        updated["capability_tier"] = entry["tier"]
        inserted = true
      end
      unless inserted
        updated = {}
        manifest.each do |key, value|
          updated["capability_tier"] = entry["tier"] if key == "service_model"
          updated[key] = value
        end
        updated["capability_tier"] = entry["tier"] unless updated.key?("capability_tier")
      end
      manifest.clear
      manifest.merge!(updated)
      changed = true
    end

    [manifest, changed]
  end

  def write_manifests(root)
    _matrix, entries, errors = derive(root)
    return [0, errors] unless errors.empty?

    changed_count = 0
    entries.each do |entry|
      manifest, changed = sync_manifest(entry, root)
      next unless changed

      path = File.join(root, "languages", entry["id"], "manifest.json")
      File.write(path, render(manifest))
      changed_count += 1
    end
    [changed_count, []]
  end

  # ------------------------------------------------------------------
  # CLI
  # ------------------------------------------------------------------

  def main(argv)
    options = { root: ROOT, write: false, check: false, write_manifests: false, receipt: nil }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/capability_matrix.rb [--write|--check|--write-manifests] [--root DIR] [--receipt FILE]"
      opts.on("--root DIR", "registry root (default #{ROOT})") { |value| options[:root] = File.expand_path(value) }
      opts.on("--receipt FILE", "capability matrix receipt path (default #{RECEIPT_PATH})") { |value| options[:receipt] = File.expand_path(value) }
      opts.on("--write", "write the capability matrix receipt") { options[:write] = true }
      opts.on("--check", "validate manifests and verify the receipt is current") { options[:check] = true }
      opts.on("--write-manifests", "sync capability claims and tiers into every manifest") { options[:write_manifests] = true }
    end
    parser.parse!(argv)
    raise "unknown arguments: #{argv.join(' ')}" unless argv.empty?
    raise "--write, --check and --write-manifests are mutually exclusive" if [options[:write], options[:check], options[:write_manifests]].count(true) > 1

    root = options[:root]
    receipt_path = options[:receipt] || File.join(root, RECEIPT_PATH)

    if options[:write_manifests]
      changed, errors = write_manifests(root)
      unless errors.empty?
        errors.first(40).each { |error| warn "error: #{error}" }
        warn "capability matrix: #{errors.length} error(s); no manifests written" if errors.length > 40
        return 1
      end
      puts "capability matrix: updated #{changed} manifest(s)"
      return 0
    end

    matrix, _entries, errors = validate(root)
    unless errors.empty?
      errors.first(40).each { |error| warn "error: #{error}" }
      warn "capability matrix: #{errors.length} error(s)" if errors.length > 40
      return 1
    end

    rendered = render(matrix)
    if options[:write]
      File.write(receipt_path, rendered)
      counts = matrix["counts"]
      puts "wrote #{receipt_path} (#{counts['languages']} languages, tiers #{counts['tiers']}, " \
           "priority target met #{counts['priority']['target_met']}/#{counts['priority']['total']})"
      0
    elsif options[:check]
      current = File.file?(receipt_path) ? File.read(receipt_path) : ""
      unless current == rendered
        warn "capability matrix receipt drift: run ruby tools/capability_matrix.rb --write"
        return 1
      end
      counts = matrix["counts"]
      puts "capability matrix: OK (#{counts['languages']} languages, tiers #{counts['tiers']}, " \
           "priority target met #{counts['priority']['target_met']}/#{counts['priority']['total']})"
      0
    else
      puts rendered
      0
    end
  rescue OptionParser::ParseError, RuntimeError => e
    warn "error: #{e.message}"
    1
  end
end

exit(CapabilityMatrix.main(ARGV)) if $PROGRAM_NAME == __FILE__
