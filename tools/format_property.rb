#!/usr/bin/env ruby
# frozen_string_literal: true

# Deterministic property/fuzz guard for the formatting models. For each
# modeled language it derives seeded whitespace mutations and truncations from
# the valid formatting corpus cases and checks the formatter invariants
# (token/trivia preservation, minimal single edit, idempotence, determinism,
# malformed-input safety), plus a fresh-process latency budget on a >=16KB
# synthetic input.

require "etc"
require "json"
require "open3"
require "optparse"
require "tempfile"

require_relative "lib/data_support"

module FormatProperty
  ROOT = File.expand_path("..", __dir__)
  MUTATIONS = %i[trailing_whitespace line_ending_flip double_newlines separator_padding].freeze

  class Lcg
    def initialize(seed)
      @state = seed.to_i & 0xffffffff
      @state = 1 if @state.zero?
    end

    def next_int(limit)
      @state = (1_664_525 * @state + 1_013_904_223) & 0xffffffff
      limit.positive? ? (@state % limit) : 0
    end
  end

  module_function

  def signature(text)
    text.each_char.reject { |character| character.match?(/\s/) }.join
  end

  def mutate(input, recipe)
    case recipe
    when :trailing_whitespace
      lines = input.split("\n", -1).map { |line| "#{line}  \t" }
      lines.join("\n")
    when :line_ending_flip
      input.include?("\r\n") ? input.gsub("\r\n", "\n") : input.gsub("\n", "\r\n")
    when :double_newlines
      "\n#{input.gsub("\n", "\n\n")}"
    when :separator_padding
      input.gsub(/([,;:]|=>|->)/, '\1 ')
    when :truncate
      chars = input.each_char.to_a
      return input if chars.length < 4

      chars.first((chars.length * 2) / 3).join
    else
      input
    end
  end

  def run_format(bin, grammar, classification, model, input)
    Tempfile.create(["format-property", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      stdout, stderr, status = Open3.capture3(bin, "format", "--grammar", grammar,
                                               "--classification", classification,
                                               "--input", file.path, "--model", model)
      raise "format failed: #{stderr}" unless status.success?

      JSON.parse(stdout)
    end
  end

  def run_format_cpu(bin, grammar, classification, model, input)
    Tempfile.create(["format-property-perf", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      before = Process.times
      stdout, stderr, status = Open3.capture3(bin, "format", "--grammar", grammar,
                                               "--classification", classification,
                                               "--input", file.path, "--model", model)
      after = Process.times
      raise "format failed: #{stderr}" unless status.success?

      cpu_ms = ((after.cutime - before.cutime) + (after.cstime - before.cstime)) * 1000.0
      [JSON.parse(stdout), cpu_ms]
    end
  end

  def median(values)
    sorted = values.sort
    middle = sorted.length / 2
    sorted.length.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  def process_language(language, options, budgets)
    state = {
      "results" => [], "bases" => 0, "cases" => 0, "performance" => "skipped", "performance_ok" => true
    }
    check = ->(name, passed) { state["results"] << { "name" => name, "passed" => passed } }

    corpus_path = File.join(options[:corpus_dir], "#{language}.json")
    model = File.join(options[:artifacts_dir], "formatting", "#{language}.smlf.json")
    grammar = File.join(options[:artifacts_dir], "languages", language, "#{language}.parg.json")
    classification = File.join(options[:artifacts_dir], "languages", language, "#{language}.smls.json")
    return state unless [corpus_path, model, grammar, classification].all? { |path| File.file?(path) }

    corpus = JSON.parse(File.read(corpus_path))
    known_cases = Array(corpus["known_issues"]).filter_map do |issue|
      section, name = issue["case"].to_s.split("/", 2)
      name if section == "document"
    end
    valid = Array(corpus["document_cases"]).reject do |entry|
      tags = Array(entry["tags"])
      entry["input"].to_s.empty? || tags.include?("malformed") || tags.include?("empty") ||
        known_cases.include?(entry["name"])
    end.sort_by { |entry| entry["name"] }
    return state if valid.empty?

    rng = Lcg.new(options[:seed] + language.bytes.sum)
    selected = valid.length <= 2 ? valid : [valid.first, valid[rng.next_int(valid.length)]].uniq
    state["bases"] = selected.length

    selected.each do |base|
      recipes = MUTATIONS.first(options[:iterations]) + [:truncate]
      recipes.each do |recipe|
        mutated = mutate(base["input"], recipe)
        state["cases"] += 1
        label = "#{language}/#{base['name']}/#{recipe}"
        begin
          result = run_format(options[:bin], grammar, classification, model, mutated)
          formatted = result["formatted"]
          edits = result["edits"]
          check.call("#{label}: token/trivia preservation", signature(mutated) == signature(formatted))
          if formatted == mutated
            check.call("#{label}: no edits when unchanged", edits.empty?)
          else
            check.call("#{label}: minimal single edit", edits.length == 1)
            again = run_format(options[:bin], grammar, classification, model, formatted)
            check.call("#{label}: idempotent", again["edits"].empty?)
            rerun = run_format(options[:bin], grammar, classification, model, mutated)
            check.call("#{label}: deterministic", rerun["formatted"] == formatted && rerun["edits"] == edits)
          end
        rescue StandardError => e
          check.call("#{label}: #{e.message.lines.first.to_s.strip}", false)
        end
      end
    end
    state
  rescue StandardError => e
    state["results"] << { "name" => "#{language}/error: #{e.message}", "passed" => false }
    state
  end

  def measure_performance(language, options, budgets)
    corpus_path = File.join(options[:corpus_dir], "#{language}.json")
    model = File.join(options[:artifacts_dir], "formatting", "#{language}.smlf.json")
    grammar = File.join(options[:artifacts_dir], "languages", language, "#{language}.parg.json")
    classification = File.join(options[:artifacts_dir], "languages", language, "#{language}.smls.json")
    return ["skipped", [], "artifacts missing"] unless [corpus_path, model, grammar, classification].all? { |path| File.file?(path) }

    corpus = JSON.parse(File.read(corpus_path))
    valid = Array(corpus["document_cases"]).reject do |entry|
      tags = Array(entry["tags"])
      entry["input"].to_s.empty? || tags.include?("malformed") || tags.include?("empty")
    end.sort_by { |entry| entry["name"] }
    return ["skipped", [], "no valid document case"] if valid.empty?

    base = valid.first["input"]
    large = base * [1, (16_384.0 / [base.bytesize, 1].max).ceil].max
    budget = (budgets.dig("languages", language, "max_median_ms") || budgets.dig("default", "max_median_ms") || 5000).to_f
    begin
      samples = Array.new(options[:perf_samples]) do
        result, cpu_ms = run_format_cpu(options[:bin], grammar, classification, model, large)
        raise "large-input format produced no output" if result["formatted"].nil?

        cpu_ms
      end
      measured = median(samples)
      if measured > budget
        ["failed", [{ "name" => "#{language}/perf: median #{format('%.1f', measured)}ms exceeds budget #{budget.round}ms", "passed" => false }], nil]
      else
        ["ok", [{ "name" => "#{language}/perf: median within budget", "passed" => true }], nil]
      end
    rescue StandardError => e
      ["failed", [{ "name" => "#{language}/perf: #{e.message.lines.first.to_s.strip}", "passed" => false }], nil]
    end
  end

  def main(argv)
    options = {
      bin: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      model_dir: File.join(ROOT, "formatting"),
      corpus_dir: File.join(ROOT, "formatting", "corpus"),
      artifacts_dir: File.expand_path("../../build/artifacts", __dir__),
      budgets: File.join(ROOT, "benchmarks", "format-perf-budgets.json"),
      receipt: File.join(ROOT, "receipts", "format-property.json"),
      report: File.join(ROOT, "receipts", "format-property.txt"),
      seed: 20_261_230,
      iterations: 4,
      perf_samples: 3,
      jobs: [[Etc.nprocessors, 2].max, 8].min,
      check: false
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--model-dir DIR") { |value| options[:model_dir] = value }
      parser.on("--corpus-dir DIR") { |value| options[:corpus_dir] = value }
      parser.on("--artifacts-dir DIR") { |value| options[:artifacts_dir] = value }
      parser.on("--budgets PATH") { |value| options[:budgets] = value }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
      parser.on("--seed N") { |value| options[:seed] = value.to_i }
      parser.on("--iterations N") { |value| options[:iterations] = [[value.to_i, 0].max, MUTATIONS.length].min }
      parser.on("--perf-samples N") { |value| options[:perf_samples] = [value.to_i, 1].max }
      parser.on("--jobs N") { |value| options[:jobs] = [value.to_i, 1].max }
      parser.on("--check", "verify committed receipt/report match without writing") { options[:check] = true }
    end.parse!(argv)

    budgets = JSON.parse(File.read(options[:budgets]))
    semantics_errors = Semalume::DataSupport.schema_errors(budgets, File.join(ROOT, "schema", "format-perf-budgets.schema.json"))
    unless semantics_errors.empty?
      warn "format_property: budget schema: #{semantics_errors.join('; ')}"
      return 1
    end

    languages = Dir.glob(File.join(options[:model_dir], "*.smlf")).sort.map { |path| File.basename(path, ".smlf") }
    states = Array.new(languages.length)
    queue = Queue.new
    languages.each_with_index { |language, index| queue << [language, index] }
    workers = Array.new([options[:jobs], languages.length].min) do
      Thread.new do
        loop do
          language, index = begin
            queue.pop(true)
          rescue ThreadError
            break
          end
          states[index] = process_language(language, options, budgets)
        end
      end
    end
    workers.each(&:join)

    all_results = []
    language_receipt = {}
    checks = 0
    passed = 0
    cases = 0
    languages.each_with_index do |language, index|
      state = states[index]
      next if state.nil?

      all_results.concat(state["results"])
      cases += state["cases"]
      performance, perf_results, = measure_performance(language, options, budgets)
      all_results.concat(perf_results)
      state["results"].concat(perf_results)
      state["results"].each do |result|
        checks += 1
        passed += 1 if result["passed"]
      end
      language_receipt[language] = {
        "bases" => state["bases"],
        "cases" => state["cases"],
        "checks" => state["results"].length,
        "passed" => state["results"].count { |result| result["passed"] },
        "performance" => performance
      }
    end
    failures = all_results.reject { |result| result["passed"] }
    receipt = {
      "kind" => "semalume.format-property-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_property.rb",
      "seed" => options[:seed],
      "iterations" => options[:iterations],
      "mutations" => MUTATIONS.first(options[:iterations]).map(&:to_s) + ["truncate"],
      "budgets" => "benchmarks/format-perf-budgets.json",
      "perf_samples" => options[:perf_samples],
      "languages" => language_receipt.length,
      "cases" => cases,
      "checks" => checks,
      "passed" => passed,
      "failures" => failures.map { |failure| failure["name"] },
      "per_language" => language_receipt
    }
    receipt_json = JSON.pretty_generate(receipt) + "\n"
    report_text = if failures.empty?
                    "Format property: #{passed} checks passed across #{language_receipt.length} languages " \
                      "(#{cases} mutated cases, seed #{options[:seed]})\n"
                  else
                    "Format property failures: #{failures.map { |failure| failure['name'] }.join(', ')}\n"
                  end

    if options[:check]
      current_receipt = File.file?(options[:receipt]) ? File.read(options[:receipt]) : ""
      current_report = File.file?(options[:report]) ? File.read(options[:report]) : ""
      if current_receipt != receipt_json || current_report != report_text
        warn "Format property receipt drift: #{options[:receipt]} (run without --check to refresh)"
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
    warn "format_property: error: #{e.message}"
    1
  end
end

exit(FormatProperty.main(ARGV)) if $PROGRAM_NAME == __FILE__
