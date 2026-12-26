#!/usr/bin/env ruby
# frozen_string_literal: true

# Adversarial token-corpus inventory and invariant gate. Collects cases tagged
# recovery/edge/utf8/crlf across all language corpora, verifies golden token
# stream invariants (byte-contiguous offsets, non-empty reconstruction,
# classified roles, valid positions), and emits a deterministic receipt.
require "json"
require "optparse"

module AdversarialBenchmark
  ROOT = File.expand_path("..", __dir__)
  TAGS = %w[recovery edge utf8 crlf unicode].freeze

  module_function

  def cases
    Dir.glob(File.join(ROOT, "languages", "*", "corpus", "corpus.json")).sort.flat_map do |path|
      corpus = JSON.parse(File.read(path))
      Array(corpus["cases"]).select { |entry| (Array(entry["tags"]) & TAGS).any? }.map do |entry|
        { "language" => corpus["language"], "name" => entry["name"], "tags" => Array(entry["tags"]),
          "input" => entry["input"], "tokens" => Array(entry["tokens"]) }
      end
    end
  end

  def verify(cases)
    failures = []
    cases.each do |entry|
      label = "#{entry['language']}/#{entry['name']}"
      bytes = entry["input"].b
      cursor = 0
      entry["tokens"].each_with_index do |token, index|
        if token["offset"] != cursor
          failures << "#{label}: token #{index} offset #{token['offset']} != #{cursor}"
          break
        end
        length = token["length"].to_i
        failures << "#{label}: token #{index} non-positive length" if length <= 0
        role = token["role"].to_s
        failures << "#{label}: token #{index} missing role" if role.empty?
        cursor += length
      end
      failures << "#{label}: tokens do not cover input (#{cursor} != #{bytes.bytesize})" unless cursor == bytes.bytesize
    end
    failures
  end

  def receipt(cases)
    by_language = cases.group_by { |entry| entry["language"] }.transform_values(&:length).sort.to_h
    { "kind" => "semalume.adversarial-token-receipt", "schema_version" => "1.0.0",
      "tags" => TAGS, "case_count" => cases.length, "by_language" => by_language }
  end

  def main(argv)
    write = nil
    check = nil
    OptionParser.new { |opts|
      opts.on("--write FILE") { |value| write = value }
      opts.on("--check FILE") { |value| check = value }
    }.parse!(argv)
    all = cases
    failures = verify(all)
    unless failures.empty?
      failures.first(20).each { |failure| warn "adversarial failure: #{failure}" }
      return 1
    end
    json = JSON.pretty_generate(receipt(all)) + "\n"
    if write
      File.write(File.join(ROOT, write), json)
      puts "wrote #{write} (#{all.length} cases)"
    elsif check
      path = File.join(ROOT, check)
      if !File.file?(path) || File.read(path) != json
        warn "adversarial receipt drift: #{check} (run --write)"
        return 1
      end
      puts "adversarial receipt: OK (#{all.length} cases)"
    else
      puts "adversarial cases: #{all.length} (all invariants pass)"
    end
    0
  end
end

exit(AdversarialBenchmark.main(ARGV)) if $PROGRAM_NAME == __FILE__
