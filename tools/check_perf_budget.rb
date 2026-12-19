#!/usr/bin/env ruby
# frozen_string_literal: true

# Performance budget gate: computes the median warm tokenize latency from a
# tokenize_bench result (or a full benchmark-warm receipt) and fails when it
# exceeds the per-language ceiling in benchmarks/perf-budgets.json.
#
# Accepts either:
#   - a full warm receipt: { "kind": "semalume.warm-benchmark-receipt",
#     "languages": { "<lang>": { "rust": { "samples_ms": [...], ... } } } }
#   - a single tokenize_bench result: { "language": "json", "samples_ms": [...] }

require "json"
require "optparse"

module CheckPerfBudget
  ROOT = File.expand_path("..", __dir__)

  module_function

  def median(values)
    sorted = values.map(&:to_f).sort
    return 0.0 if sorted.empty?

    middle = sorted.length / 2
    sorted.length.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  def parse_args(argv)
    options = {
      receipt: File.join(ROOT, "receipts", "benchmark-warm.json"),
      budgets: File.join(ROOT, "benchmarks", "perf-budgets.json"),
    }
    OptionParser.new do |parser|
      parser.on("--receipt FILE") { |value| options[:receipt] = value }
      parser.on("--budgets FILE") { |value| options[:budgets] = value }
    end.parse!(argv)
    options
  end

  def measurements(receipt)
    if receipt["kind"] == "semalume.warm-benchmark-receipt"
      (receipt["languages"] || {}).filter_map do |language, entry|
        next unless entry["rust"].is_a?(Hash) && entry["rust"]["samples_ms"].is_a?(Array)

        [language, entry["rust"]]
      end.to_h
    elsif receipt["samples_ms"].is_a?(Array) && receipt["language"]
      { receipt["language"] => receipt }
    else
      raise "unrecognized receipt shape: expected a warm receipt or a tokenize_bench result"
    end
  end

  def run(options)
    receipt = JSON.parse(File.read(options[:receipt]))
    budgets = JSON.parse(File.read(options[:budgets]))
    languages = budgets.fetch("languages")
    failures = []
    checked = 0
    measurements(receipt).each do |language, result|
      budget = languages[language]
      unless budget
        puts "skip #{language}: no budget entry"
        next
      end
      samples = result["samples_ms"]
      if samples.empty?
        failures << "#{language}: no samples in receipt"
        next
      end
      if result["tokens"].to_i <= 0
        failures << "#{language}: tokenize produced no tokens"
        next
      end
      measured = median(samples)
      ceiling = budget.fetch("max_median_ms").to_f
      checked += 1
      if measured > ceiling
        failures << format("%s: median %.2fms exceeds budget %.2fms", language, measured, ceiling)
      else
        puts format("ok %s: median %.2fms <= budget %.2fms", language, measured, ceiling)
      end
    end
    failures << "no measurements matched any budget language" if checked.zero?
    if failures.empty?
      puts "Performance budget: #{checked} language(s) within budget"
      0
    else
      warn "Performance budget failures:"
      failures.each { |failure| warn "  - #{failure}" }
      1
    end
  rescue StandardError => e
    warn "check_perf_budget: error: #{e.message}"
    1
  end

  def main(argv)
    run(parse_args(argv))
  end
end

exit(CheckPerfBudget.main(ARGV)) if $PROGRAM_NAME == __FILE__
