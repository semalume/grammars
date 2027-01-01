#!/usr/bin/env ruby
# frozen_string_literal: true

# Compiler/sealer for Semalume semantic-overlay sources (`*.smlo`).
#
# A source file is a JSON document with an `overlay` payload plus optional
# title/description/language_version metadata. Compilation pairs the payload
# with the compiled grammar and semantics checksums from the language package
# and writes a sealed `semalume.semantic-overlay` artifact (`<id>.smlo.json`),
# matching the semalume-rs SemanticOverlayArtifact contract.
#
#   ruby tools/compile_semantic_overlay.rb \
#     --source languages/json/json.smlo \
#     --package ../build/artifacts/languages/json/json.package.json \
#     --output ../build/artifacts/languages/json/json.smlo.json

require "json"
require "optparse"
require_relative "lib/canonical_json"

module SemanticOverlayCompiler
  KIND = "semalume.semantic-overlay"
  SCHEMA_VERSION = "1.0.0"
  SYMBOL_KINDS = %w[
    function method class struct enum trait interface namespace module constant
    type tag label property field macro decorator exception declaration variable
  ].freeze
  CLASSIFICATIONS = %w[definition reference import export].freeze
  SOURCE_KEYS = %w[kind schema_version title description language_version overlay].freeze
  OVERLAY_KEYS = %w[
    scopes definition_roles reference_roles import_roles export_roles symbol_kinds selectors
  ].freeze
  SELECTOR_KEYS = %w[
    capture path role kind exclude_paths classification symbol_kind
  ].freeze
  ROLE_KEYS = %w[definition_roles reference_roles import_roles export_roles].freeze

  class Error < StandardError; end

  module_function

  def string_array(value, label)
    unless value.is_a?(Array) && value.all? { |item| item.is_a?(String) && !item.strip.empty? }
      raise Error, "#{label} must be an array of non-empty strings"
    end
    value
  end

  def validate_overlay(overlay)
    raise Error, "overlay must be an object" unless overlay.is_a?(Hash)

    unknown = overlay.keys - OVERLAY_KEYS
    raise Error, "overlay has unknown keys: #{unknown.join(', ')}" unless unknown.empty?

    scopes = overlay["scopes"] || []
    raise Error, "overlay.scopes must be an array" unless scopes.is_a?(Array)

    scopes.each_with_index do |pair, index|
      unless pair.is_a?(Hash) && pair["open"].is_a?(String) && !pair["open"].empty? &&
             pair["close"].is_a?(String) && !pair["close"].empty?
        raise Error, "overlay.scopes[#{index}] needs non-empty open and close strings"
      end
      unknown = pair.keys - %w[open close]
      raise Error, "overlay.scopes[#{index}] has unknown keys: #{unknown.join(', ')}" unless unknown.empty?
    end

    ROLE_KEYS.each { |key| string_array(overlay[key], "overlay.#{key}") if overlay.key?(key) }

    symbol_kinds = overlay["symbol_kinds"] || {}
    raise Error, "overlay.symbol_kinds must be an object" unless symbol_kinds.is_a?(Hash)

    symbol_kinds.each do |prefix, kind|
      raise Error, "overlay.symbol_kinds contains an empty role prefix" if prefix.to_s.strip.empty?
      unless SYMBOL_KINDS.include?(kind)
        raise Error, "overlay.symbol_kinds.#{prefix}: unknown symbol kind #{kind.inspect}"
      end
    end

    selectors = overlay["selectors"] || []
    raise Error, "overlay.selectors must be an array" unless selectors.is_a?(Array)

    selectors.each_with_index do |rule, index|
      raise Error, "overlay.selectors[#{index}] must be an object" unless rule.is_a?(Hash)

      unknown = rule.keys - SELECTOR_KEYS
      unless unknown.empty?
        raise Error, "overlay.selectors[#{index}] has unknown keys: #{unknown.join(', ')}"
      end
      %w[capture path role kind exclude_paths].each do |key|
        string_array(rule[key], "overlay.selectors[#{index}].#{key}") if rule.key?(key)
      end
      unless %w[capture path role kind].any? { |key| rule[key].is_a?(Array) && !rule[key].empty? }
        raise Error, "overlay.selectors[#{index}] needs capture/path/role/kind"
      end
      if rule["classification"].nil? && rule["symbol_kind"].nil?
        raise Error, "overlay.selectors[#{index}] needs classification or symbol_kind"
      end
      if rule["classification"] && !CLASSIFICATIONS.include?(rule["classification"])
        raise Error, "overlay.selectors[#{index}]: unknown classification #{rule['classification'].inspect}"
      end
      if rule["symbol_kind"] && !SYMBOL_KINDS.include?(rule["symbol_kind"])
        raise Error, "overlay.selectors[#{index}]: unknown symbol_kind #{rule['symbol_kind'].inspect}"
      end
    end

    declared = %w[scopes definition_roles reference_roles import_roles export_roles symbol_kinds selectors]
      .any? { |key| value = overlay[key]; value.is_a?(Array) ? !value.empty? : value.is_a?(Hash) && !value.empty? }
    raise Error, "overlay declares no scopes, role rules, symbol kinds, or selectors" unless declared

    overlay
  end

  def load_source(path)
    source = JSON.parse(File.read(path))
    raise Error, "#{path}: source must be a JSON object" unless source.is_a?(Hash)

    unknown = source.keys - SOURCE_KEYS
    raise Error, "#{path}: unknown keys: #{unknown.join(', ')}" unless unknown.empty?

    if source.key?("kind") && source["kind"] != "semalume.semantic-overlay-source"
      raise Error, "#{path}: unexpected kind #{source['kind'].inspect}"
    end
    if source.key?("schema_version") && source["schema_version"] != SCHEMA_VERSION
      raise Error, "#{path}: unexpected schema_version #{source['schema_version'].inspect}"
    end
    validate_overlay(source["overlay"])
    source
  rescue JSON::ParserError => e
    raise Error, "#{path}: invalid JSON: #{e.message}"
  end

  def compile(source_path:, package_path:)
    source = load_source(source_path)
    package = JSON.parse(File.read(package_path))
    language = package["id"].to_s
    raise Error, "#{package_path}: package id missing" if language.empty?

    grammar_checksum = package.dig("artifacts", "grammar", "checksum").to_s
    semantics_checksum = package.dig("artifacts", "semantics", "checksum").to_s
    unless grammar_checksum.match?(/\Asha256:[0-9a-f]{64}\z/) &&
           semantics_checksum.match?(/\Asha256:[0-9a-f]{64}\z/)
      raise Error, "#{package_path}: missing compiled grammar/semantics checksums"
    end

    artifact = {
      "kind" => KIND,
      "schema_version" => SCHEMA_VERSION,
      "language" => language,
      "grammar_checksum" => grammar_checksum,
      "semantics_checksum" => semantics_checksum,
      "overlay" => source["overlay"]
    }
    %w[title description language_version].each do |field|
      artifact[field] = source[field] if source.key?(field)
    end
    Semalume::CanonicalJSON.with_checksum(artifact)
  end

  def main(argv)
    options = {}
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/compile_semantic_overlay.rb --source FILE --package FILE --output FILE"
      opts.on("--source PATH", "overlay source (.smlo)") { |value| options[:source] = File.expand_path(value) }
      opts.on("--package PATH", "compiled language package (.package.json)") { |value| options[:package] = File.expand_path(value) }
      opts.on("--output PATH", "sealed overlay artifact output (.smlo.json)") { |value| options[:output] = File.expand_path(value) }
    end
    parser.parse!(argv)
    %i[source package output].each do |key|
      raise Error, "missing --#{key}" unless options[key]
    end

    artifact = compile(source_path: options[:source], package_path: options[:package])
    File.write(options[:output], Semalume::CanonicalJSON.pretty(artifact))
    0
  rescue Error => e
    warn "compile_semantic_overlay: #{e.message}"
    1
  end
end

exit(SemanticOverlayCompiler.main(ARGV)) if $PROGRAM_NAME == __FILE__
