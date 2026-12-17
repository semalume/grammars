#!/usr/bin/env ruby
# frozen_string_literal: true

# Captures a reference golden token vector from the pinned Rouge lexer for a
# sample input. Records token types, values, byte offsets/lengths and
# line/column positions, asserts that concatenated token values reconstruct the
# input, and optionally maps each Rouge token type to its Semalume role using
# the shared mapping table.

require "digest"
require "json"
require "optparse"
require "rouge"

module RougeGolden
  module_function

  def line_column(input, offset)
    prefix = input.byteslice(0, offset) || ""
    line = prefix.count("\n") + 1
    line_start = prefix.rindex("\n")
    column_text = line_start ? prefix[(line_start + 1)..] || "" : prefix
    [line, column_text.length + 1]
  end

  def load_mapping(path)
    mapping = {}
    File.readlines(path, chomp: true).drop(1).each do |line|
      next if line.empty?

      qualname, role = line.split("\t", -1)
      mapping[qualname] = role
    end
    mapping
  end

  def golden(lexer_tag, input, mapping: nil)
    lexer = Rouge::Lexer.find(lexer_tag)
    raise "no Rouge lexer for tag #{lexer_tag.inspect}" unless lexer

    offset = 0
    tokens = []
    lexer.lex(input).each do |token, value|
      length = value.bytesize
      line, column = line_column(input, offset)
      record = {
        "type" => token.qualname.to_s,
        "value" => value,
        "offset" => offset,
        "length" => length,
        "line" => line,
        "column" => column,
      }
      if mapping
        role = mapping[token.qualname.to_s]
        raise "unmapped Rouge token type #{token.qualname}" if role.nil?

        record["role"] = role
      end
      tokens << record
      offset += length
    end
    reconstructed = tokens.map { |entry| entry["value"] }.join
    raise "Rouge token values did not reconstruct the input" unless reconstructed == input

    {
      "kind" => "rouge.golden-vector",
      "schema_version" => "1.0.0",
      "rouge_version" => Rouge.version.to_s,
      "lexer" => lexer_tag,
      "input_sha256" => "sha256:#{Digest::SHA256.hexdigest(input)}",
      "tokens" => tokens,
    }
  end

  def main(argv)
    options = { mapping: nil, output: nil }
    OptionParser.new do |parser|
      parser.on("--lexer TAG") { |value| options[:lexer] = value }
      parser.on("--input PATH") { |value| options[:input] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--output PATH") { |value| options[:output] = value }
    end.parse!(argv)
    raise "--lexer TAG is required" unless options[:lexer]
    raise "--input PATH is required" unless options[:input]

    input = File.read(options[:input])
    mapping = options[:mapping] ? load_mapping(options[:mapping]) : nil
    vector = golden(options[:lexer], input, mapping: mapping)
    output = JSON.pretty_generate(vector) + "\n"
    if options[:output]
      File.write(options[:output], output)
    else
      $stdout.write(output)
    end
  end
end

RougeGolden.main(ARGV) if $PROGRAM_NAME == __FILE__
