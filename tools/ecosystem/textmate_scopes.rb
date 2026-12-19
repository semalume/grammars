#!/usr/bin/env ruby
# frozen_string_literal: true

# Maps TextMate scope selectors to canonical Semalume semantic roles using
# mapping/ecosystem/textmate-scopes.tsv (exact match, then longest dotted
# prefix; descendant selectors take the last component; leading `-` exclusion
# markers are stripped). Emits a deterministic semalume.ecosystem-map report.

require "json"
require "optparse"
require_relative "lib/ecosystem"

module TextmateScopes
  module_function

  def parse_args(argv)
    options = {
      mapping: File.join(Ecosystem::MAPPING_DIR, "textmate-scopes.tsv"),
      vocabulary: Ecosystem::DEFAULT_VOCABULARY,
      input: nil,
      output: nil,
    }
    OptionParser.new do |parser|
      parser.on("--input PATH") { |value| options[:input] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--output PATH") { |value| options[:output] = value }
    end.parse!(argv)
    options
  end

  def run(options)
    roles = Ecosystem.vocabulary_roles(options[:vocabulary])
    mapping = Ecosystem.load_mapping(options[:mapping])
    Ecosystem.validate_roles!(mapping[:entries], roles, options[:mapping])
    selectors = options[:input] ? Ecosystem.read_lines(options[:input]) : []
    entries = selectors.map do |selector|
      matched = Ecosystem.resolve_selector(mapping, selector)
      {
        "selector" => selector,
        "role" => matched ? matched[:role] : nil,
        "modifiers" => matched ? matched[:modifiers] : [],
        "matched" => matched ? matched[:key] : nil,
      }
    end
    report = {
      "kind" => "semalume.ecosystem-map",
      "schema_version" => "1.0.0",
      "ecosystem" => "textmate",
      "tool" => "grammars/tools/ecosystem/textmate_scopes.rb",
      "mapping" => File.basename(options[:mapping]),
      "entries" => entries,
      "mapped" => entries.count { |entry| entry["role"] },
      "unmapped" => entries.count { |entry| entry["role"].nil? },
    }
    if options[:output]
      Ecosystem.write_json(options[:output], report)
    else
      puts Semalume::CanonicalJSON.pretty(report)
    end
    report
  end

  def main(argv)
    options = parse_args(argv)
    run(options)
    0
  end
end

exit(TextmateScopes.main(ARGV)) if $PROGRAM_NAME == __FILE__
