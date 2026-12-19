#!/usr/bin/env ruby
# frozen_string_literal: true

# Converts a tree-sitter highlight query (highlights.scm) into a Semalume
# semantic-role compatibility overlay: every @capture in the query is mapped
# through mapping/ecosystem/treesitter-captures.tsv (exact capture name, then
# progressively shorter dotted prefixes); node/capture associations are
# extracted from top-level patterns for reference.

require "json"
require "optparse"
require_relative "lib/ecosystem"

module TreesitterHighlights
  module_function

  def parse_args(argv)
    options = {
      mapping: File.join(Ecosystem::MAPPING_DIR, "treesitter-captures.tsv"),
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

  # Removes `;` line comments while leaving quoted strings intact.
  def strip_comments(text)
    lines = text.each_line.map do |line|
      out = +""
      quote = nil
      index = 0
      while index < line.length
        char = line[index]
        if quote
          out << char
          if char == "\\"
            out << line[index + 1].to_s
            index += 2
            next
          end
          quote = nil if char == quote
        elsif char == '"' || char == "'"
          quote = char
          out << char
        elsif char == ";"
          break
        else
          out << char
        end
        index += 1
      end
      out
    end
    lines.join
  end

  def parse_query(text)
    cleaned = strip_comments(text)
    captures = cleaned.scan(/@([A-Za-z_][A-Za-z0-9_.]*)/).flatten.uniq.sort
    nodes = []
    cleaned.each_line do |line|
      stripped = line.strip
      next unless stripped.start_with?("(")

      node_match = /\A\(([A-Za-z_][A-Za-z0-9_.]*)/.match(stripped)
      next unless node_match

      node = node_match[1]
      line_captures = stripped.scan(/@([A-Za-z_][A-Za-z0-9_.]*)/).flatten.uniq
      next if line_captures.empty?

      nodes << { "node" => node, "captures" => line_captures.map { |capture| "@#{capture}" }.sort }
    end
    { captures: captures, nodes: nodes }
  end

  def run(options)
    roles = Ecosystem.vocabulary_roles(options[:vocabulary])
    mapping = Ecosystem.load_mapping(options[:mapping])
    Ecosystem.validate_roles!(mapping[:entries], roles, options[:mapping])
    parsed = parse_query(File.read(options[:input]))
    capture_roles = {}
    unmapped = []
    parsed[:captures].each do |capture|
      matched = Ecosystem.resolve_dotted(mapping, capture)
      if matched
        capture_roles["@#{capture}"] = {
          "role" => matched[:role],
          "modifiers" => matched[:modifiers],
          "matched" => matched[:key],
        }
      else
        unmapped << "@#{capture}"
      end
    end
    report = {
      "kind" => "semalume.ecosystem-map",
      "schema_version" => "1.0.0",
      "ecosystem" => "treesitter",
      "tool" => "grammars/tools/ecosystem/treesitter_highlights.rb",
      "mapping" => File.basename(options[:mapping]),
      "source" => File.basename(options[:input]),
      "captures" => capture_roles,
      "unmapped_captures" => unmapped.sort,
      "nodes" => parsed[:nodes],
      "mapped" => capture_roles.length,
      "unmapped" => unmapped.length,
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

exit(TreesitterHighlights.main(ARGV)) if $PROGRAM_NAME == __FILE__
