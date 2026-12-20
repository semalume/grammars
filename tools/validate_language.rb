#!/usr/bin/env ruby
# frozen_string_literal: true

# Validates a Semalume language directory: manifest completeness and
# provenance, DSL source references (.parg grammar, .smls semantics) and
# source hashes, compiled package pairing in the build tree, corpus checksum
# pins, token-stream coverage/reconstruction, and vocabulary compliance.

require "digest"
require "json"
require "optparse"
require_relative "lib/canonical_json"

module ValidateLanguage
  module_function

  def load_json(path)
    JSON.parse(File.read(path))
  rescue StandardError => e
    raise "cannot parse #{path}: #{e.message}"
  end

  def sha256_file(path)
    "sha256:#{Digest::SHA256.hexdigest(File.read(path))}"
  end

  LINT_KINDS = %w[
    duplicate-declaration unresolved-reference cycle label-pattern
    duplicate-label extended-type relation-reference
  ].freeze
  LINT_SEVERITIES = %w[error warning info].freeze
  SELECTOR_KEYS = %w[capture path role kind exclude_paths].freeze
  SELECTOR_COLLECTIONS = %w[declarations references nodes edges labels selectors scope].freeze

  def validate_lint_rules(lint, errors)
    rules = lint["rules"]
    unless rules.is_a?(Array) && !rules.empty?
      errors << "compiled semantic-lint has no rules"
      return
    end
    codes = {}
    rules.each do |rule|
      code = rule["code"].to_s
      errors << "compiled semantic-lint rule missing code" if code.empty?
      errors << "compiled semantic-lint duplicate rule code #{code.inspect}" if codes.key?(code)
      codes[code] = true
      errors << "rule #{code}: unknown severity #{rule["severity"].inspect}" unless LINT_SEVERITIES.include?(rule["severity"])
      errors << "rule #{code}: unknown kind #{rule["kind"].inspect}" unless LINT_KINDS.include?(rule["kind"])
      if rule["normalize"] && !%w[exact lowercase uppercase].include?(rule["normalize"])
        errors << "rule #{code}: unknown normalize #{rule["normalize"].inspect}"
      end
      SELECTOR_COLLECTIONS.each do |collection|
        next unless rule.key?(collection)

        selectors = rule[collection]
        unless selectors.is_a?(Array) && !selectors.empty?
          errors << "rule #{code}: #{collection} must be a non-empty array"
          next
        end
        selectors.each_with_index do |selector, index|
          unless selector.is_a?(Hash)
            errors << "rule #{code}: #{collection}[#{index}] is not an object"
            next
          end
          unknown = selector.keys - SELECTOR_KEYS
          errors << "rule #{code}: #{collection}[#{index}] unknown keys #{unknown.join(', ')}" unless unknown.empty?
          unless %w[capture path role kind].any? { |key| selector.key?(key) }
            errors << "rule #{code}: #{collection}[#{index}] needs capture/path/role/kind"
          end
        end
      end
    end
    (lint["catalogue"] || []).each do |entry|
      unless %w[implemented planned].include?(entry["status"])
        errors << "catalogue #{entry["code"].inspect}: unknown status #{entry["status"].inspect}"
      end
    end
  end

  def validate(language_dir, schema_dir, vocabulary_path, build_dir: nil)
    errors = []
    warnings = []
    manifest_path = File.join(language_dir, "manifest.json")
    unless File.file?(manifest_path)
      return { errors: ["missing manifest.json"], warnings: [] }
    end

    manifest = load_json(manifest_path)
    vocabulary = load_json(vocabulary_path)
    roles = vocabulary.fetch("roles").map { |role| role.fetch("name") }
    modifiers = vocabulary.fetch("modifiers").map { |modifier| modifier.fetch("name") }

    %w[kind schema_version id title version entries artifacts service_model provenance license].each do |field|
      errors << "manifest missing #{field}" unless manifest.key?(field)
    end
    errors << "manifest kind mismatch" unless manifest["kind"] == "semalume.language"
    errors << "manifest schema mismatch" unless manifest["schema_version"] == "1.0.0"
    language = manifest["id"].to_s
    unless language.match?(/\A[a-z][a-z0-9_]*\z/)
      errors << "invalid language id #{language.inspect}"
    end

    service_model = manifest["service_model"] || {}
    capabilities = service_model["capabilities"] || {}
    errors << "service_model.capabilities.highlighting required" unless capabilities.key?("highlighting")

    provenance = manifest["provenance"] || {}
    %w[upstream upstream_version upstream_class license].each do |field|
      errors << "provenance missing #{field}" if provenance[field].nil? || provenance[field].to_s.empty?
    end
    if provenance["upstream"].to_s.downcase.include?("rouge") && !provenance["license"].to_s.include?("MIT")
      warnings << "Rouge provenance should carry the MIT license notice"
    end
    errors << "pygments_notice not recorded" unless provenance.key?("pygments_notice")

    # Source trees hold DSL sources only; compiled packages live in the build tree.
    Dir.glob(File.join(language_dir, "*.{parg.json,smll.json,smlc,smlt,smla,smlf,semalume,semalume.json}")).sort.each do |stray|
      errors << "retired/compiled file in source tree: #{File.basename(stray)}"
    end

    artifacts = manifest["artifacts"] || {}
    if artifacts.key?("classification")
      errors << "manifest artifacts.classification is retired; use artifacts.semantics (.smls)"
    end
    source_hashes = {}
    source_specs = {
      "grammar" => [".parg", true],
      "semantics" => [".smls", true],
      "semantic_lint" => [".smll", false],
    }
    source_specs.each do |kind, (ext, required)|
      ref = artifacts[kind]
      if ref.nil?
        errors << "manifest artifacts.#{kind} missing" if required
        next
      end
      relpath = ref["path"].to_s
      errors << "manifest artifacts.#{kind}.path must be a #{ext} DSL source" unless relpath.end_with?(ext)
      path = File.join(language_dir, relpath)
      if File.file?(path)
        actual = sha256_file(path)
        source_hashes[kind] = actual
        if ref["source_hash"].nil?
          errors << "manifest artifacts.#{kind}.source_hash missing"
        elsif ref["source_hash"] != actual
          errors << "#{kind} source hash mismatch: manifest #{ref["source_hash"]} vs actual #{actual}"
        end
      else
        errors << "artifact source missing: #{ref["path"]}"
      end
    end

    grammar_source = manifest["grammar_source"]
    if grammar_source
      if grammar_source["repository"] != "parsanol/grammars"
        errors << "grammar_source.repository must be parsanol/grammars"
      end
      %w[branch commit path sha256].each do |field|
        unless grammar_source[field].is_a?(String) && !grammar_source[field].empty?
          errors << "grammar_source.#{field} missing"
        end
      end
      unless grammar_source["commit"].to_s.match?(/\A[0-9a-f]{40}\z/)
        errors << "grammar_source.commit must be a 40-char sha"
      end
      unless grammar_source["sha256"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
        errors << "grammar_source.sha256 must be a sha256 digest"
      end
      if source_hashes["grammar"] && grammar_source["sha256"] != source_hashes["grammar"]
        errors << "grammar_source.sha256 does not match materialized grammar source"
      end
    end

    # Compiled packages are build outputs: build/artifacts/languages/<id>/
    build_dir ||= ENV["SEMALUME_BUILD_DIR"] || File.expand_path("../../build/artifacts/languages", __dir__)
    pkg_dir = File.join(build_dir, language)
    parg_out = File.join(pkg_dir, "#{language}.parg.json")
    smls_out = File.join(pkg_dir, "#{language}.smls.json")
    package_out = File.join(pkg_dir, "#{language}.package.json")
    grammar_checksum = nil
    semantics_checksum = nil
    semantics_artifact = {}
    if File.file?(parg_out) && File.file?(smls_out)
      parg = load_json(parg_out)
      smls = load_json(smls_out)
      grammar_checksum = parg["checksum"]
      semantics_checksum = smls["checksum"]
      errors << "compiled semantics kind #{smls["kind"].inspect} != \"semalume.semantics\"" unless smls["kind"] == "semalume.semantics"
      errors << "compiled semantics language #{smls["language"].inspect} != #{language.inspect}" if smls["language"] && smls["language"] != language
      grammar_ref = smls["grammar"] || {}
      errors << "compiled semantics pairs with a different grammar checksum" unless grammar_ref["checksum"] == grammar_checksum
      errors << "compiled semantics grammar file #{grammar_ref["file"].inspect} != #{language}.parg" unless grammar_ref["file"] == "#{language}.parg"
      if source_hashes["grammar"] && grammar_ref["source_hash"] != source_hashes["grammar"]
        errors << "compiled semantics grammar source_hash is stale"
      end
      source_ref = smls["source"] || {}
      errors << "compiled semantics source file #{source_ref["file"].inspect} != #{language}.smls" unless source_ref["file"] == "#{language}.smls"
      if source_hashes["semantics"] && source_ref["hash"] != source_hashes["semantics"]
        errors << "compiled semantics source hash is stale"
      end
      errors << "compiled language package missing: #{File.basename(package_out)}" unless File.file?(package_out)
      semantics_artifact = smls
    else
      warnings << "compiled language package missing at #{pkg_dir} (run semalume build --only languages)"
    end

    # Optional declarative semantic-lint profile (.smll -> .smll.json), a
    # compiled build output paired with the language source hash.
    lint_out = File.join(pkg_dir, "#{language}.smll.json")
    if artifacts.key?("semantic_lint")
      if File.file?(lint_out)
        lint = load_json(lint_out)
        errors << "compiled semantic-lint kind #{lint["kind"].inspect} != \"semalume.semantic-lint\"" unless lint["kind"] == "semalume.semantic-lint"
        errors << "compiled semantic-lint schema_version #{lint["schema_version"].inspect} != \"1.0.0\"" unless lint["schema_version"] == "1.0.0"
        errors << "compiled semantic-lint language #{lint["language"].inspect} != #{language.inspect}" unless lint["language"] == language
        stored = lint["checksum"].to_s
        computed = Semalume::CanonicalJSON.checksum(lint)
        errors << "compiled semantic-lint checksum mismatch: #{stored} != #{computed}" unless stored == computed
        source_ref = lint["source"] || {}
        if source_hashes["semantic_lint"]
          errors << "compiled semantic-lint source file #{source_ref["file"].inspect} != #{File.basename(artifacts.dig("semantic_lint", "path").to_s)}" unless source_ref["file"] == File.basename(artifacts.dig("semantic_lint", "path").to_s)
          errors << "compiled semantic-lint source hash is stale" unless source_ref["hash"] == source_hashes["semantic_lint"]
        end
        validate_lint_rules(lint, errors)
      else
        warnings << "compiled semantic-lint package missing at #{lint_out}"
      end
    elsif File.file?(lint_out)
      warnings << "compiled semantic-lint package present without manifest artifacts.semantic_lint: #{lint_out}"
    end

    (semantics_artifact["bindings"] || []).each do |binding|
      errors << "unknown role #{binding["role"].inspect}" unless roles.include?(binding["role"])
      Array(binding["modifiers"]).each do |modifier|
        errors << "unknown modifier #{modifier.inspect}" unless modifiers.include?(modifier)
      end
    end

    if semantics_artifact.key?("delegate")
      delegate = semantics_artifact["delegate"]
      if !delegate.is_a?(Hash)
        errors << "compiled semantics delegate must be an object"
      else
        case delegate["kind"]
        when "delegating"
          %w[root language].each do |name|
            ref = delegate[name]
            unless ref.is_a?(Hash) && ref["language"].is_a?(String) && !ref["language"].empty? &&
                   ref["entry"].is_a?(String) && !ref["entry"].empty?
              errors << "compiled semantics delegate #{name} must name a language and entry"
            end
          end
          unless delegate["needle"].is_a?(String) && !delegate["needle"].empty?
            errors << "compiled semantics delegate needle must be a non-empty string"
          end
        when "literate"
          %w[base tex].each do |name|
            ref = delegate[name]
            unless ref.is_a?(Hash) && ref["language"].is_a?(String) && !ref["language"].empty? &&
                   ref["entry"].is_a?(String) && !ref["entry"].empty?
              errors << "compiled semantics delegate #{name} must name a language and entry"
            end
          end
          unless %w[auto bird latex].include?(delegate["style"])
            errors << "compiled semantics delegate style #{delegate["style"].inspect} is not auto, bird, or latex"
          end
        else
          errors << "compiled semantics delegate kind #{delegate["kind"].inspect} is not delegating or literate"
        end
      end
    end

    corpus_path = File.join(language_dir, manifest["corpus"].to_s)
    if manifest["corpus"] && File.file?(corpus_path)
      corpus = load_json(corpus_path)
      errors << "corpus language mismatch" unless corpus["language"] == language
      errors << "corpus schema mismatch" unless corpus["schema_version"] == "1.0.0"
      corpus_artifacts = corpus["artifacts"] || {}
      if grammar_checksum
        errors << "corpus grammar checksum stale" unless corpus_artifacts["grammar_checksum"] == grammar_checksum
      end
      if semantics_checksum
        errors << "corpus semantics checksum stale" unless corpus_artifacts["semantics_checksum"] == semantics_checksum
      end
      if corpus_artifacts.key?("classification_checksum")
        errors << "corpus artifacts.classification_checksum is retired; use semantics_checksum"
      end
      (corpus["cases"] || []).each do |test_case|
        input = test_case["input"].to_s
        cursor = 0
        test_case.fetch("tokens").each do |token|
          errors << "#{test_case["name"]}: token gap/overlap at #{token["offset"]}" unless token["offset"] == cursor
          errors << "#{test_case["name"]}: token length invalid" unless token["length"].is_a?(Integer) && token["length"].positive?
          cursor += token["length"].to_i
          errors << "#{test_case["name"]}: unknown token role #{token["role"].inspect}" unless roles.include?(token["role"])
          Array(token["modifiers"]).each do |modifier|
            errors << "#{test_case["name"]}: unknown token modifier #{modifier.inspect}" unless modifiers.include?(modifier)
          end
        end
        errors << "#{test_case["name"]}: tokens do not cover input bytes (#{cursor} vs #{input.bytesize})" unless cursor == input.bytesize
      end
    elsif manifest["corpus"]
      errors << "corpus file missing: #{manifest["corpus"]}"
    end

    schema = load_json(File.join(schema_dir, "language-manifest.schema.json")) rescue nil
    errors << "manifest schema unreadable" if schema.nil?

    { errors: errors, warnings: warnings }
  end

  def main(argv)
    options = { schema_dir: File.expand_path("../schema", __dir__) }
    OptionParser.new do |parser|
      parser.on("--language-dir DIR") { |value| options[:language_dir] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--schema-dir DIR") { |value| options[:schema_dir] = value }
      parser.on("--build-dir DIR") { |value| options[:build_dir] = value }
    end.parse!(argv)
    raise "--language-dir is required" unless options[:language_dir]
    raise "--vocabulary is required" unless options[:vocabulary]

    result = validate(options[:language_dir], options[:schema_dir], options[:vocabulary],
                      build_dir: options[:build_dir])
    result[:warnings].each { |message| warn "warning: #{message}" }
    result[:errors].each { |message| warn "error: #{message}" }
    if result[:errors].empty?
      puts "valid: #{options[:language_dir]}"
      exit 0
    else
      exit 1
    end
  end
end

ValidateLanguage.main(ARGV) if $PROGRAM_NAME == __FILE__
