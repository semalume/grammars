#!/usr/bin/env ruby
# frozen_string_literal: true

# Formatting conformance: exercises the SML4 block formatting models
# (formatting/*.smlf) over the formatting corpus fixtures across
# full/range/on-type, checking determinism, minimality, idempotence and
# token/trivia (non-whitespace) preservation.

require "json"
require "open3"
require "optparse"
require "tempfile"

module FormatConformance
  module_function

  def signature(text)
    text.each_char.reject { |character| character.match?(/\s/) }.join
  end

  def run_format(bin, grammar, classification, model, input, extra)
    Tempfile.create(["format-input", ".txt"]) do |file|
      file.write(input)
      file.flush
      args = [bin, "format", "--grammar", grammar, "--classification", classification,
              "--input", file.path, "--model", model] + extra
      stdout, stderr, status = Open3.capture3(*args)
      raise "format failed: #{stderr}" unless status.success?

      JSON.parse(stdout)
    end
  end

  def main(argv)
    options = {
      bin: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      corpus_dir: File.expand_path("../formatting/corpus", __dir__),
      artifacts_dir: File.expand_path("../../build/artifacts", __dir__),
      receipt: File.expand_path("../receipts/format-conformance.json", __dir__),
      report: File.expand_path("../receipts/format-conformance.txt", __dir__),
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--corpus-dir DIR") { |value| options[:corpus_dir] = value }
      parser.on("--artifacts-dir DIR") { |value| options[:artifacts_dir] = value }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
    end.parse!(argv)

    results = []
    check = ->(name, passed) { results << { "name" => name, "passed" => passed } }

    Dir.glob(File.join(options[:corpus_dir], "*.json")).sort.each do |fixture_path|
      fixture = JSON.parse(File.read(fixture_path))
      language = fixture["language"]
      grammar = File.join(options[:artifacts_dir], "languages", language, "#{language}.parg.json")
      classification = File.join(options[:artifacts_dir], "languages", language, "#{language}.smls.json")
      model = File.join(options[:artifacts_dir], "formatting", "#{language}.smlf.json")
      next unless File.file?(grammar) && File.file?(classification) && File.file?(model)

      Array(fixture["document_cases"]).each do |test_case|
        input = test_case["input"]
        expected = test_case["formatted"]
        name = "#{language}/document/#{test_case['name']}"
        result = run_format(options[:bin], grammar, classification, model, input, [])
        formatted = result["formatted"]
        check.call("#{name}: formatted", formatted == expected)
        edits = result["edits"]
        next if formatted == input

        check.call("#{name}: minimal single edit", edits.length == 1)
        first_diff = (0...[input.bytesize, formatted.bytesize].min).find do |index|
          input.getbyte(index) != formatted.getbyte(index)
        end
        check.call("#{name}: edit starts at first difference", edits.dig(0, "start") == first_diff)
        check.call("#{name}: token/trivia preservation", signature(input) == signature(formatted))
        again = run_format(options[:bin], grammar, classification, model, formatted, [])
        check.call("#{name}: idempotent", again["edits"].empty?)
      end

      Array(fixture["range_cases"]).each do |test_case|
        input = test_case["input"]
        expected = test_case["formatted"]
        name = "#{language}/range/#{test_case['name']}"
        extra = ["--range", "#{test_case['start']}:#{test_case['end']}"]
        result = run_format(options[:bin], grammar, classification, model, input, extra)
        check.call("#{name}: formatted", result["formatted"] == expected)
        check.call("#{name}: token/trivia preservation", signature(input) == signature(result["formatted"]))
      end

      Array(fixture["on_type_cases"]).each do |test_case|
        input = test_case["input"]
        expected = test_case["formatted"]
        name = "#{language}/on_type/#{test_case['name']}"
        extra = ["--on-type", test_case["typed"], "--offset", test_case["offset"].to_s]
        result = run_format(options[:bin], grammar, classification, model, input, extra)
        check.call("#{name}: formatted", result["formatted"] == expected)
      end
    end

    failures = results.reject { |result| result["passed"] }
    receipt = {
      "kind" => "semalume.format-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_conformance.rb",
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures.map { |failure| failure["name"] },
      "results" => results,
    }
    File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
    if failures.empty?
      File.write(options[:report], "Format conformance: #{results.length} checks passed\n")
      puts "Format conformance: #{results.length} checks passed"
      exit 0
    else
      File.write(options[:report], "Format conformance failures: #{failures.map { |f| f['name'] }.join(', ')}\n")
      warn "Format conformance failures: #{failures.map { |f| f['name'] }.join(', ')}"
      exit 1
    end
  end
end

FormatConformance.main(ARGV) if $PROGRAM_NAME == __FILE__
