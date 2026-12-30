#!/usr/bin/env ruby
# frozen_string_literal: true

# Differential formatting oracle gate. Validates the recorded differential
# fixtures (formatting/differential/*.json): each case records a reference
# formatter output and the Semalume output, plus any documented intentional
# differences with rationale. The gate re-runs the Semalume formatter to catch
# drift, requires every non-matching case to document its differences, and can
# optionally re-run the reference formatters when they are installed.

require "json"
require "open3"
require "optparse"
require "tempfile"
require "tmpdir"

require_relative "lib/data_support"

module FormatDifferential
  ROOT = File.expand_path("..", __dir__)

  module_function

  def run_semalume(bin, language, artifacts_dir, input)
    model = File.join(artifacts_dir, "formatting", "#{language}.smlf.json")
    grammar = File.join(artifacts_dir, "languages", language, "#{language}.parg.json")
    classification = File.join(artifacts_dir, "languages", language, "#{language}.smls.json")
    [model, grammar, classification].each do |path|
      raise "missing artifact: #{path}" unless File.file?(path)
    end
    Tempfile.create(["format-differential", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      stdout, stderr, status = Open3.capture3(bin, "format", "--grammar", grammar,
                                               "--classification", classification,
                                               "--input", file.path, "--model", model)
      raise "format failed: #{stderr}" unless status.success?

      JSON.parse(stdout)["formatted"]
    end
  end

  def run_reference(reference, input)
    executable = reference["command"].first
    unless ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, executable)) }
      return [nil, "reference executable `#{executable}` is not installed"]
    end
    Dir.mktmpdir do |dir|
      path = File.join(dir, "input.#{reference['extension']}")
      File.binwrite(path, input)
      command = reference["command"].map { |arg| arg.gsub("{file}", path) }
      stdout, stderr, status = Open3.capture3(*command)
      unless status.success?
        return [nil, "reference command failed: #{stderr.lines.first.to_s.strip}"]
      end
      captured = reference["output"] == "in_place" ? File.binread(path) : stdout
      captured.force_encoding(Encoding::UTF_8)
      [captured, nil]
    end
  rescue StandardError => e
    [nil, "reference command error: #{e.message}"]
  end

  def main(argv)
    options = {
      bin: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      fixtures_dir: File.join(ROOT, "formatting", "differential"),
      artifacts_dir: File.expand_path("../../build/artifacts", __dir__),
      receipt: File.join(ROOT, "receipts", "format-differential.json"),
      report: File.join(ROOT, "receipts", "format-differential.txt"),
      verify_reference: false,
      check: false
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--fixtures-dir DIR") { |value| options[:fixtures_dir] = value }
      parser.on("--artifacts-dir DIR") { |value| options[:artifacts_dir] = value }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
      parser.on("--[no-]verify-reference", "re-run installed reference formatters against recorded outputs") { |value| options[:verify_reference] = value }
      parser.on("--check", "verify committed receipt/report match without writing") { options[:check] = true }
    end.parse!(argv)

    fixture_paths = Dir.glob(File.join(options[:fixtures_dir], "*.json")).sort
    raise "no differential fixtures in #{options[:fixtures_dir]}" if fixture_paths.empty?

    results = []
    check = ->(name, passed) { results << { "name" => name, "passed" => passed } }
    fixture_summaries = []
    reference_warnings = []

    fixture_paths.each do |path|
      fixture = JSON.parse(File.read(path))
      language = File.basename(path, ".json")
      schema_errors = Semalume::DataSupport.schema_errors(fixture, File.join(ROOT, "schema", "formatting-differential.schema.json"))
      unless schema_errors.empty?
        schema_errors.each { |error| check.call("#{language}/schema: #{error}", false) }
        next
      end
      check.call("#{language}: fixture language matches filename", fixture["language"] == language)
      reference = fixture["reference"]
      matched = 0
      documented = 0
      fixture["cases"].each do |test_case|
        name = "#{language}/#{test_case['name']}"
        actual = run_semalume(options[:bin], language, options[:artifacts_dir], test_case["input"])
        check.call("#{name}: semalume output matches fixture", actual == test_case["semalume_output"])
        expected_match = test_case["reference_output"] == test_case["semalume_output"]
        check.call("#{name}: match classification", test_case["matches"] == expected_match)
        if expected_match
          check.call("#{name}: no spurious intentional differences", test_case["intentional_differences"].empty?)
          matched += 1
        else
          documented += 1
          check.call("#{name}: intentional differences documented",
                     !test_case["intentional_differences"].empty? &&
                       test_case["intentional_differences"].all? { |entry| !entry["rationale"].to_s.strip.empty? })
        end
        next unless options[:verify_reference]

        reference_output, warning = run_reference(reference, test_case["input"])
        if warning
          reference_warnings << "#{language}: #{warning}"
        elsif reference_output != test_case["reference_output"]
          check.call("#{name}: recorded reference output matches live #{reference['name']}", false)
        end
      end
      fixture_summaries << {
        "language" => language,
        "reference" => reference["name"],
        "reference_version" => reference["version"],
        "cases" => fixture["cases"].length,
        "matches" => matched,
        "documented_differences" => documented
      }
    end

    failures = results.reject { |result| result["passed"] }
    receipt = {
      "kind" => "semalume.format-differential-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_differential.rb",
      "languages" => fixture_summaries.length,
      "cases" => fixture_summaries.sum { |entry| entry["cases"] },
      "matches" => fixture_summaries.sum { |entry| entry["matches"] },
      "documented_differences" => fixture_summaries.sum { |entry| entry["documented_differences"] },
      "fixtures" => fixture_summaries,
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures.map { |failure| failure["name"] },
      "results" => results
    }
    receipt_json = JSON.pretty_generate(receipt) + "\n"
    report_text = if failures.empty?
                    "Format differential: #{receipt['cases']} cases across #{receipt['languages']} languages " \
                      "(#{receipt['matches']} match, #{receipt['documented_differences']} documented differences)\n"
                  else
                    "Format differential failures: #{failures.map { |failure| failure['name'] }.join(', ')}\n"
                  end

    reference_warnings.uniq.each { |warning| warn "reference verification skipped: #{warning}" }

    if options[:check]
      current_receipt = File.file?(options[:receipt]) ? File.read(options[:receipt]) : ""
      current_report = File.file?(options[:report]) ? File.read(options[:report]) : ""
      if current_receipt != receipt_json || current_report != report_text
        warn "Format differential receipt drift: #{options[:receipt]} (run without --check to refresh)"
        return 1
      end
    else
      File.write(options[:receipt], receipt_json)
      File.write(options[:report], report_text)
    end

    if failures.empty?
      puts report_text.strip
      0
    else
      warn report_text.strip
      1
    end
  rescue StandardError => e
    warn "format_differential: error: #{e.message}"
    1
  end
end

exit(FormatDifferential.main(ARGV)) if $PROGRAM_NAME == __FILE__
