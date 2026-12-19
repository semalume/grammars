#!/usr/bin/env ruby
# frozen_string_literal: true

# Maps Prism token names and Lezer/highlight tags to canonical Semalume
# semantic roles using mapping/ecosystem/prism-tokens.tsv or lezer-tags.tsv.
# Prism names accept an optional `token.`/`.token.` prefix and dotted chains
# resolve by longest prefix; Lezer tags accept an optional `tags.` prefix and
# function-style tags such as `function(variableName)` match exactly.

require "json"
require "optparse"
require_relative "lib/ecosystem"

module PrismLezer
  MAPPINGS = {
    "prism" => "prism-tokens.tsv",
    "lezer" => "lezer-tags.tsv",
  }.freeze

  module_function

  def parse_args(argv)
    options = {
      ecosystem: "prism",
      mapping: nil,
      vocabulary: Ecosystem::DEFAULT_VOCABULARY,
      input: nil,
      output: nil,
    }
    OptionParser.new do |parser|
      parser.on("--ecosystem NAME", %w[prism lezer]) { |value| options[:ecosystem] = value }
      parser.on("--input PATH") { |value| options[:input] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--output PATH") { |value| options[:output] = value }
    end.parse!(argv)
    options[:mapping] ||= File.join(Ecosystem::MAPPING_DIR, MAPPINGS.fetch(options[:ecosystem]))
    options
  end

  def normalize_candidate(ecosystem, raw)
    text = raw.strip
    return text.sub(/\Atags\./, "") if ecosystem == "lezer"

    text.sub(/\A\.?token\./, "").sub(/\A\.token\.?/, "")
  end

  def run(options)
    roles = Ecosystem.vocabulary_roles(options[:vocabulary])
    mapping = Ecosystem.load_mapping(options[:mapping])
    Ecosystem.validate_roles!(mapping[:entries], roles, options[:mapping])
    tokens = options[:input] ? Ecosystem.read_lines(options[:input]) : []
    entries = tokens.map do |token|
      candidate = normalize_candidate(options[:ecosystem], token)
      matched =
        if options[:ecosystem] == "lezer"
          mapping[:index][candidate]
        else
          Ecosystem.resolve_dotted(mapping, candidate)
        end
      {
        "token" => token,
        "candidate" => candidate,
        "role" => matched ? matched[:role] : nil,
        "modifiers" => matched ? matched[:modifiers] : [],
        "matched" => matched ? matched[:key] : nil,
      }
    end
    report = {
      "kind" => "semalume.ecosystem-map",
      "schema_version" => "1.0.0",
      "ecosystem" => options[:ecosystem],
      "tool" => "grammars/tools/ecosystem/prism_lezer.rb",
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

exit(PrismLezer.main(ARGV)) if $PROGRAM_NAME == __FILE__
