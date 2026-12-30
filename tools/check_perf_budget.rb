#!/usr/bin/env ruby
# frozen_string_literal: true

# Performance budget gate: enforces latency, throughput and memory SLOs from
# benchmarks/perf-budgets.json against benchmark receipts.
#
# Accepts:
#   - a full warm receipt: { "kind": "semalume.warm-benchmark-receipt",
#     "languages": { "<lang>": { "rust": { "samples_ms": [...], ... } } } }
#   - a competitive receipt: { "kind": "semalume.competitive-benchmark-receipt",
#     "measurements": { "tokenize": { "<lang>": { "large": { "<engine>": ... } } } } }
#   - a single tokenize_bench result: { "language": "json", "samples_ms": [...] }
#
# For competitive receipts the gate checks the primary in-process Semalume
# engine per language (compiled plan, Auto in-process, interpreter, then
# runtime) against the top-level budget fields, plus the fresh-process CLI
# engine against the nested "cli" budget fields when present. Ratios and
# metrics that are not recorded are skipped unless --strict-metrics is given.

require "json"
require "optparse"

module CheckPerfBudget
  ROOT = File.expand_path("..", __dir__)
  IN_PROCESS_ORDER = %w[
    semalume_rs_compiled
    semalume_rs_in_process
    semalume_rs_interpreter
    ruby-magnus
    python-pyo3
    typescript-wasm
  ].freeze

  module_function

  def median(values)
    sorted = values.map(&:to_f).sort
    return 0.0 if sorted.empty?

    middle = sorted.length / 2
    sorted.length.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  def percentile(values, fraction)
    sorted = values.map(&:to_f).sort
    return 0.0 if sorted.empty?

    rank = (sorted.length - 1) * fraction.to_f
    lower = rank.floor
    upper = rank.ceil
    return sorted[lower] if lower == upper

    weight = rank - lower
    sorted[lower] + ((sorted[upper] - sorted[lower]) * weight)
  end

  def parse_args(argv)
    options = {
      receipt: File.join(ROOT, "receipts", "benchmark-warm.json"),
      budgets: File.join(ROOT, "benchmarks", "perf-budgets.json"),
      input_kind: nil,
      strict_metrics: false,
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/check_perf_budget.rb [options]"
      parser.on("--receipt FILE") { |value| options[:receipt] = value }
      parser.on("--budgets FILE") { |value| options[:budgets] = value }
      parser.on("--input-kind KIND", "Competitive receipt input kind to check (default: budget input_kind or large)") do |value|
        options[:input_kind] = value
      end
      parser.on("--strict-metrics", "Fail when a budgeted metric is not recorded in the receipt") do
        options[:strict_metrics] = true
      end
    end.parse!(argv)
    options
  end

  def samples?(record)
    record.is_a?(Hash) && (record["samples_ms"].is_a?(Array) && !record["samples_ms"].empty? || record["median_ms"].is_a?(Numeric))
  end

  def metric_values(record, bytes)
    samples = Array(record["samples_ms"]).map(&:to_f)
    med = record["median_ms"].is_a?(Numeric) ? record["median_ms"].to_f : (samples.empty? ? nil : median(samples))
    p95 = record["p95_ms"].is_a?(Numeric) ? record["p95_ms"].to_f : (samples.empty? ? nil : percentile(samples, 0.95))
    p99 = record["p99_ms"].is_a?(Numeric) ? record["p99_ms"].to_f : (samples.empty? ? nil : percentile(samples, 0.99))
    tokens = record["tokens"]
    mb_per_second = record["mb_per_second"]
    if !mb_per_second.is_a?(Numeric) && med&.positive? && bytes.to_i.positive?
      mb_per_second = ((bytes.to_f / 1_000_000.0) / (med / 1000.0)).round(4)
    end
    tokens_per_second = record["tokens_per_second"]
    if !tokens_per_second.is_a?(Numeric) && med&.positive? && tokens.is_a?(Numeric)
      tokens_per_second = (tokens.to_f / (med / 1000.0)).round(2)
    end
    memory = record["peak_rss_bytes"] || record["rss_bytes"] || record["memory_bytes"]
    {
      "median_ms" => med,
      "p95_ms" => p95,
      "p99_ms" => p99,
      "mb_per_second" => mb_per_second,
      "tokens_per_second" => tokens_per_second,
      "tokens" => tokens,
      "peak_rss_bytes" => memory,
    }
  end

  def candidates_for(receipt, options = {})
    case receipt["kind"]
    when "semalume.warm-benchmark-receipt"
      (receipt["languages"] || {}).flat_map do |language, entry|
        next [] unless entry.is_a?(Hash)

        bytes = entry.dig("input", "bytes") || entry.dig("rust", "input_bytes")
        list = []
        if entry["rust"].is_a?(Hash)
          list << {
            language: language, engine: "rust", record: entry["rust"], bytes: bytes,
            input_kind: nil, budget_section: "default", fallback_to_default: false, label: language
          }
        end
        if entry["rust_compiled"].is_a?(Hash)
          list << {
            language: language, engine: "rust_compiled", record: entry["rust_compiled"], bytes: bytes,
            input_kind: nil, budget_section: "default", fallback_to_default: false,
            label: "#{language}/rust_compiled"
          }
        end
        list
      end
    when "semalume.competitive-benchmark-receipt"
      input_kind = options[:input_kind] || "large"
      tokenize = receipt.dig("measurements", "tokenize") || {}
      tokenize.flat_map do |language, kinds|
        next [] unless kinds.is_a?(Hash)

        kind = if kinds.key?(input_kind)
                 input_kind
               elsif kinds.key?("large")
                 "large"
               else
                 kinds.keys.first
               end
        entry = kinds[kind]
        next [] unless entry.is_a?(Hash)

        list = []
        primary_name = IN_PROCESS_ORDER.find { |name| samples?(entry[name]) }
        if primary_name
          bytes = entry.dig(primary_name, "input_bytes") || receipt.dig("inputs", language, kind, "bytes")
          list << {
            language: language, engine: primary_name, record: entry[primary_name], bytes: bytes,
            input_kind: kind, budget_section: "default", fallback_to_default: false,
            label: "#{language}/#{kind}/#{primary_name}"
          }
        end
        if samples?(entry["semalume_rust_cli"])
          bytes = entry.dig("semalume_rust_cli", "input_bytes") || receipt.dig("inputs", language, kind, "bytes")
          list << {
            language: language, engine: "semalume_rust_cli", record: entry["semalume_rust_cli"],
            bytes: bytes, input_kind: kind, budget_section: "cli", fallback_to_default: primary_name.nil?,
            label: "#{language}/#{kind}/semalume_rust_cli"
          }
        end
        list
      end
    else
      if receipt["samples_ms"].is_a?(Array) && receipt["language"]
        [{
          language: receipt["language"], engine: "tokenize_bench", record: receipt,
          bytes: receipt["input_bytes"], input_kind: nil, budget_section: "default",
          fallback_to_default: false, label: receipt["language"]
        }]
      else
        raise "unrecognized receipt shape: expected a warm receipt, competitive receipt or tokenize_bench result"
      end
    end
  end

  # Backwards-compatible language => record projection used by older callers.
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

  def measured_languages(receipt)
    case receipt["kind"]
    when "semalume.warm-benchmark-receipt"
      (receipt["languages"] || {}).keys
    when "semalume.competitive-benchmark-receipt"
      (receipt.dig("measurements", "tokenize") || {}).keys
    else
      receipt["language"] ? [receipt["language"]] : []
    end
  end

  def budget_for(candidate, language_budget)
    if candidate[:budget_section] == "cli"
      cli_budget = language_budget["cli"]
      return cli_budget if cli_budget.is_a?(Hash)
      return language_budget if candidate[:fallback_to_default]

      return nil
    end
    language_budget
  end

  def check_max(failures, notes, label, name, value, limit, unit, strict_metrics)
    return if limit.nil?

    if value.nil?
      if strict_metrics
        failures << "#{label}: #{name} is not recorded (--strict-metrics)"
      else
        notes << "#{label}: #{name} not recorded; skipped"
      end
      return
    end
    failures << format("%s: %s %.2f%s exceeds budget %.2f%s", label, name, value, unit, limit, unit) if value.to_f > limit.to_f
  end

  def check_min(failures, notes, label, name, value, limit, unit, strict_metrics)
    return if limit.nil?

    if value.nil?
      if strict_metrics
        failures << "#{label}: #{name} is not recorded (--strict-metrics)"
      else
        notes << "#{label}: #{name} not recorded; skipped"
      end
      return
    end
    failures << format("%s: %s %.4f%s is below budget %.4f%s", label, name, value, unit, limit, unit) if value.to_f < limit.to_f
  end

  def check_memory(failures, notes, label, value, limit, strict_metrics)
    return if limit.nil?

    if value.nil?
      if strict_metrics
        failures << "#{label}: peak RSS is not recorded (--strict-metrics)"
      else
        notes << "#{label}: peak RSS not recorded; skipped"
      end
      return
    end
    failures << format("%s: peak RSS %d bytes exceeds budget %d bytes", label, value.to_i, limit.to_i) if value.to_f > limit.to_f
  end

  def evaluate(candidate, budget, strict_metrics: false)
    failures = []
    notes = []
    label = candidate[:label]
    record = candidate[:record]
    metrics = metric_values(record, candidate[:bytes])

    failures << "#{label}: tokenize produced no tokens" if metrics["tokens"].to_i <= 0
    check_max(failures, notes, label, "median", metrics["median_ms"], budget["max_median_ms"], "ms", strict_metrics)
    check_max(failures, notes, label, "p95", metrics["p95_ms"], budget["max_p95_ms"], "ms", strict_metrics)
    check_max(failures, notes, label, "p99", metrics["p99_ms"], budget["max_p99_ms"], "ms", strict_metrics)
    check_min(failures, notes, label, "throughput", metrics["mb_per_second"], budget["min_mb_per_second"], " MB/s", strict_metrics)
    check_min(failures, notes, label, "tokens/s", metrics["tokens_per_second"], budget["min_tokens_per_second"], " tokens/s", strict_metrics)
    check_memory(failures, notes, label, metrics["peak_rss_bytes"], budget["max_peak_rss_bytes"], strict_metrics)
    [failures, notes, metrics]
  end

  def run(options)
    receipt = JSON.parse(File.read(options[:receipt]))
    budgets = JSON.parse(File.read(options[:budgets]))
    languages = budgets.fetch("languages")
    candidates = candidates_for(receipt, input_kind: options[:input_kind] || budgets["input_kind"])
    failures = []
    notes = []
    checked = 0

    measured = measured_languages(receipt)
    measured.each do |language|
      failures << "#{language}: no budget entry" unless languages.key?(language)
    end
    languages.each_key do |language|
      puts "skip #{language}: not measured in receipt" unless measured.include?(language)
    end

    candidates.each do |candidate|
      language = candidate[:language]
      language_budget = languages[language]
      next unless language_budget

      budget = budget_for(candidate, language_budget)
      unless budget
        notes << "#{candidate[:label]}: no cli budget entry; skipped"
        next
      end

      candidate_failures, candidate_notes, metrics = evaluate(
        candidate, budget, strict_metrics: options[:strict_metrics]
      )
      failures.concat(candidate_failures)
      notes.concat(candidate_notes)
      checked += 1
      if candidate_failures.empty?
        summary = ["median #{(metrics['median_ms'] || 0).round(2)}ms"]
        summary << "p95 #{(metrics['p95_ms'] || 0).round(2)}ms" if budget["max_p95_ms"]
        summary << "MB/s #{(metrics['mb_per_second'] || 0).round(4)}" if budget["min_mb_per_second"]
        summary << "tokens/s #{(metrics['tokens_per_second'] || 0).round(2)}" if budget["min_tokens_per_second"]
        summary << "RSS #{(metrics['peak_rss_bytes'] || 0).to_i}B" if budget["max_peak_rss_bytes"] && metrics["peak_rss_bytes"]
        puts "ok #{candidate[:label]}: #{summary.join(', ')}"
      end
    end

    notes.each { |note| puts note }
    failures << "no measurements matched any budget language" if checked.zero? && failures.empty?
    if failures.empty?
      puts "Performance budget: #{checked} measurement(s) within budget"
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
