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
# engine per language/input kind (compiled plan, Auto in-process, interpreter,
# then runtime) against the per-kind budget (`input_kinds.<kind>`, falling back
# to the top-level fields), the fresh-process CLI engine against the nested
# "cli" budget, and the primary streaming engine against the "streaming"
# budget. Competitive receipts must carry a verifiable quiet-host verdict:
# contended or unverifiable receipts fail the gate so contention can never
# silently pass. `--verify-aggregation` recomputes percentiles, throughput and
# streaming totals from the recorded raw samples and fails on any mismatch.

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
  STREAMING_ORDER = %w[
    semalume_rs_stateful_append
    semalume_rs_restart_per_chunk
  ].freeze
  RECORD_STAT_FIELDS = %w[median_ms p50_ms p95_ms p99_ms min_ms max_ms mean_ms stdev_ms].freeze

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

  # Deterministic aggregation matching tools/benchmark_competitive.rb.
  def recompute_stats(samples)
    values = Array(samples).map(&:to_f).sort
    count = values.length
    return nil if count.zero?

    mean = values.sum / count
    variance = values.sum { |value| (value - mean)**2 } / count
    {
      "median_ms" => median(values).round(4),
      "p50_ms" => percentile(values, 0.50).round(4),
      "p95_ms" => percentile(values, 0.95).round(4),
      "p99_ms" => percentile(values, 0.99).round(4),
      "min_ms" => values.first.round(4),
      "max_ms" => values.last.round(4),
      "mean_ms" => mean.round(4),
      "stdev_ms" => Math.sqrt(variance).round(4),
    }
  end

  def parse_args(argv)
    options = {
      receipt: File.join(ROOT, "receipts", "benchmark-warm.json"),
      budgets: File.join(ROOT, "benchmarks", "perf-budgets.json"),
      input_kind: nil,
      strict_metrics: false,
      require_quiet: true,
      verify_aggregation: false,
      all_input_kinds: false,
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/check_perf_budget.rb [options]"
      parser.on("--receipt FILE") { |value| options[:receipt] = value }
      parser.on("--budgets FILE") { |value| options[:budgets] = value }
      parser.on("--input-kind KIND", "Competitive receipt input kind to check (default: budget input_kind or large)") do |value|
        options[:input_kind] = value
      end
      parser.on("--[no-]all-input-kinds", "Check every input kind present in the receipt (tokenize and streaming)") do |value|
        options[:all_input_kinds] = value
      end
      parser.on("--strict-metrics", "Fail when a budgeted metric is not recorded in the receipt") do
        options[:strict_metrics] = true
      end
      parser.on("--[no-]require-quiet", "Fail when a competitive receipt is contended or has no verifiable quiet-host verdict (default on)") do |value|
        options[:require_quiet] = value
      end
      parser.on("--verify-aggregation", "Recompute percentiles/throughput from raw samples and fail on mismatch") do
        options[:verify_aggregation] = true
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
      "wasm_linear_memory_bytes" => record["wasm_linear_memory_bytes"],
    }
  end

  def streaming_metric_values(record)
    total_ms = record["total_ms"]
    if !total_ms.is_a?(Numeric) && record["round_total_ms"].is_a?(Array) && !record["round_total_ms"].empty?
      total_ms = median(record["round_total_ms"])
    end
    ttft_ms = record["ttft_ms"]
    if !ttft_ms.is_a?(Numeric) && record["ttft_samples_ms"].is_a?(Array) && !record["ttft_samples_ms"].empty?
      ttft_ms = median(record["ttft_samples_ms"])
    end
    bytes = record["input_bytes"].to_i
    tokens = record["tokens"]
    mb_per_second = record["mb_per_second"]
    if !mb_per_second.is_a?(Numeric) && total_ms.is_a?(Numeric) && total_ms.positive? && bytes.positive?
      mb_per_second = ((bytes.to_f / 1_000_000.0) / (total_ms / 1000.0)).round(4)
    end
    tokens_per_second = record["tokens_per_second"]
    if !tokens_per_second.is_a?(Numeric) && total_ms.is_a?(Numeric) && total_ms.positive? && tokens.is_a?(Numeric)
      tokens_per_second = (tokens.to_f / (total_ms / 1000.0)).round(2)
    end
    memory = record["peak_rss_bytes"] || record["rss_bytes"] || record["memory_bytes"]
    {
      "ttft_ms" => ttft_ms,
      "total_ms" => total_ms,
      "mb_per_second" => mb_per_second,
      "tokens_per_second" => tokens_per_second,
      "tokens" => tokens,
      "peak_rss_bytes" => memory,
      "wasm_linear_memory_bytes" => record["wasm_linear_memory_bytes"],
      "chunks" => record["chunks"],
      "strategy" => record["strategy"],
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
      requested = options[:input_kind] || "large"
      all_kinds = options[:all_input_kinds]
      tokenize = receipt.dig("measurements", "tokenize") || {}
      candidates = tokenize.flat_map do |language, kinds|
        next [] unless kinds.is_a?(Hash)

        selected = if all_kinds
                     kinds.keys
                   elsif kinds.key?(requested)
                     [requested]
                   elsif kinds.key?("large")
                     ["large"]
                   else
                     [kinds.keys.first]
                   end
        selected.compact.reject { |kind| options[:only_kind] && kind != options[:only_kind] }.flat_map do |kind|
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
      end
      if all_kinds || requested == "streaming"
        streaming = receipt.dig("measurements", "streaming")
        if streaming.is_a?(Hash)
          streaming.each do |language, engines|
            next unless engines.is_a?(Hash)

            name = STREAMING_ORDER.find { |candidate_name| engines[candidate_name].is_a?(Hash) }
            next unless name

            record = engines[name]
            candidates << {
              language: language, engine: name, record: record,
              bytes: record["input_bytes"], input_kind: "streaming",
              budget_section: "streaming", fallback_to_default: false, streaming: true,
              label: "#{language}/streaming/#{name}"
            }
          end
        end
      end
      candidates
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
    kind = candidate[:input_kind]
    kind_budget = if kind && language_budget["input_kinds"].is_a?(Hash) &&
                     language_budget["input_kinds"][kind].is_a?(Hash)
                    language_budget["input_kinds"][kind]
                  else
                    language_budget
                  end
    if candidate[:budget_section] == "cli"
      cli_budget = kind_budget["cli"] || language_budget["cli"]
      return cli_budget if cli_budget.is_a?(Hash)
      return candidate[:fallback_to_default] ? kind_budget : nil
    end
    kind_budget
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

  # Optional max metric: only checked when the engine reports it (native
  # engines have no WASM linear memory).
  def check_optional_max(failures, label, name, value, limit, unit)
    return if limit.nil? || value.nil?

    failures << format("%s: %s %.2f%s exceeds budget %.2f%s", label, name, value, unit, limit, unit) if value.to_f > limit.to_f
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
    check_optional_max(failures, label, "wasm linear memory", metrics["wasm_linear_memory_bytes"],
                       budget["max_wasm_linear_memory_bytes"], " bytes")
    [failures, notes, metrics]
  end

  def evaluate_streaming(candidate, budget, strict_metrics: false)
    failures = []
    notes = []
    label = candidate[:label]
    metrics = streaming_metric_values(candidate[:record])

    failures << "#{label}: streaming produced no tokens" if metrics["tokens"].to_i <= 0
    check_max(failures, notes, label, "ttft", metrics["ttft_ms"], budget["max_ttft_ms"], "ms", strict_metrics)
    check_max(failures, notes, label, "total", metrics["total_ms"], budget["max_total_ms"], "ms", strict_metrics)
    check_min(failures, notes, label, "throughput", metrics["mb_per_second"], budget["min_mb_per_second"],
              " MB/s", strict_metrics)
    check_min(failures, notes, label, "tokens/s", metrics["tokens_per_second"], budget["min_tokens_per_second"],
              " tokens/s", strict_metrics)
    check_memory(failures, notes, label, metrics["peak_rss_bytes"], budget["max_peak_rss_bytes"], strict_metrics)
    check_optional_max(failures, label, "wasm linear memory", metrics["wasm_linear_memory_bytes"],
                       budget["max_wasm_linear_memory_bytes"], " bytes")
    [failures, notes, metrics]
  end

  # Competitive receipts must prove a quiet host: the verdict must be true and
  # every recorded load sample must be at or below the recorded threshold.
  def quiet_failures(receipt, require_quiet: true)
    return [] unless receipt["kind"] == "semalume.competitive-benchmark-receipt"

    machine = receipt["machine"].is_a?(Hash) ? receipt["machine"] : {}
    failures = []
    unless machine.key?("quiet_host")
      failures << "receipt does not record a quiet_host verdict; contention cannot be verified" if require_quiet
      return failures
    end
    threshold = machine["quiet_threshold"]
    loads = load_samples(machine)
    peak = loads.max
    verdict = machine["quiet_host"] == true
    if require_quiet && !verdict
      failures << format(
        "receipt was captured on a contended host (quiet_host=%s, peak load %s, threshold %s); contention cannot pass the budget gate",
        machine["quiet_host"].inspect, peak ? format("%.2f", peak) : "unknown", threshold.inspect
      )
    end
    if threshold.nil?
      failures << "receipt is missing quiet_threshold; quiet host cannot be verified" if require_quiet
    elsif peak && peak.to_f > threshold.to_f
      if require_quiet
        failures << format("receipt load sample peak %.2f exceeds quiet_threshold %.2f", peak.to_f, threshold.to_f)
      elsif verdict
        failures << format("receipt claims quiet_host=true but load sample peak %.2f exceeds quiet_threshold %.2f",
                           peak.to_f, threshold.to_f)
      end
    end
    if require_quiet && loads.empty?
      failures << "receipt records no load-average samples; quiet host cannot be verified"
    end
    failures
  end

  def load_samples(machine)
    loads = Array(machine["load_average_samples"]).filter_map do |sample|
      value = sample.is_a?(Hash) ? sample["load_average"] : sample
      value.is_a?(Array) && !value.empty? ? value[0].to_f : nil
    end
    %w[load_average_start load_average_end load_average_mid].each do |key|
      value = machine[key]
      loads << value[0].to_f if value.is_a?(Array) && !value.empty?
    end
    loads
  end

  def compare_metric(failures, label, name, recorded, expected, tolerance)
    return if recorded.nil? || expected.nil?

    return if (recorded.to_f - expected.to_f).abs <= tolerance

    failures << format("%s: aggregation mismatch for %s (recorded %.4f, recomputed %.4f)",
                       label, name, recorded.to_f, expected.to_f)
  end

  def verify_tokenize_record(failures, label, record, bytes)
    samples = Array(record["samples_ms"])
    return if samples.empty?

    failures << "#{label}: iterations #{record['iterations'].inspect} != recorded samples #{samples.length}" \
      if record.key?("iterations") && record["iterations"].to_i != samples.length
    stats = recompute_stats(samples)
    RECORD_STAT_FIELDS.each do |field|
      compare_metric(failures, label, field, record[field], stats[field], 0.001)
    end
    if record.dig("aggregation", "sample_count") &&
       record.dig("aggregation", "sample_count").to_i != samples.length
      failures << "#{label}: aggregation.sample_count #{record.dig('aggregation', 'sample_count')} != #{samples.length}"
    end
    med = median(samples)
    return unless med.positive?

    if bytes.to_i.positive?
      expected_mb = ((bytes.to_f / 1_000_000.0) / (med / 1000.0)).round(4)
      compare_metric(failures, label, "mb_per_second", record["mb_per_second"], expected_mb, 0.0002)
    end
    return unless record["tokens"].is_a?(Numeric)

    expected_tokens = (record["tokens"].to_f / (med / 1000.0)).round(2)
    compare_metric(failures, label, "tokens_per_second", record["tokens_per_second"], expected_tokens, 0.01)
  end

  def verify_streaming_record(failures, label, record)
    chunk_samples = Array(record["chunk_samples_ms"])
    return if chunk_samples.empty?

    failures << "#{label}: streaming iterations #{record['iterations'].inspect} != recorded chunk samples #{chunk_samples.length}" \
      if record.key?("iterations") && record["iterations"].to_i != chunk_samples.length
    stats = recompute_stats(chunk_samples)
    RECORD_STAT_FIELDS.each do |field|
      compare_metric(failures, label, field, record[field], stats[field], 0.001)
    end
    round_totals = Array(record["round_total_ms"]).map(&:to_f)
    compare_metric(failures, label, "total_ms", record["total_ms"], median(round_totals).round(4), 0.001) unless round_totals.empty?
    ttfts = Array(record["ttft_samples_ms"]).map(&:to_f)
    compare_metric(failures, label, "ttft_ms", record["ttft_ms"], median(ttfts).round(4), 0.001) unless ttfts.empty?
    total = record["total_ms"].is_a?(Numeric) ? record["total_ms"].to_f : median(round_totals)
    return unless total.positive?

    bytes = record["input_bytes"].to_i
    if bytes.positive?
      expected_mb = ((bytes.to_f / 1_000_000.0) / (total / 1000.0)).round(4)
      compare_metric(failures, label, "mb_per_second", record["mb_per_second"], expected_mb, 0.0002)
    end
    return unless record["tokens"].is_a?(Numeric)

    expected_tokens = (record["tokens"].to_f / (total / 1000.0)).round(2)
    compare_metric(failures, label, "tokens_per_second", record["tokens_per_second"], expected_tokens, 0.01)
  end

  # Recomputes every stored aggregate from the recorded raw samples and fails
  # when a receipt does not deterministically follow from its own samples.
  def verify_aggregation_failures(receipt)
    failures = []
    tokenize = receipt.dig("measurements", "tokenize")
    if tokenize.is_a?(Hash)
      tokenize.each do |language, kinds|
        next unless kinds.is_a?(Hash)

        kinds.each do |kind, entry|
          next unless entry.is_a?(Hash)

          entry.each do |engine, record|
            next unless record.is_a?(Hash) && record["samples_ms"].is_a?(Array)

            bytes = record["input_bytes"] || receipt.dig("inputs", language, kind, "bytes")
            verify_tokenize_record(failures, "#{language}/#{kind}/#{engine}: aggregation", record, bytes)
          end
        end
      end
    end
    streaming = receipt.dig("measurements", "streaming")
    if streaming.is_a?(Hash)
      streaming.each do |language, engines|
        next unless engines.is_a?(Hash)

        engines.each do |engine, record|
          next unless record.is_a?(Hash)

          verify_streaming_record(failures, "#{language}/streaming/#{engine}: aggregation", record)
        end
      end
    end
    failures
  end

  def run(options)
    receipt = JSON.parse(File.read(options[:receipt]))
    budgets = JSON.parse(File.read(options[:budgets]))
    languages = budgets.fetch("languages")
    candidates = candidates_for(
      receipt,
      input_kind: options[:input_kind] || budgets["input_kind"],
      all_input_kinds: options.fetch(:all_input_kinds, false)
    )
    failures = []
    notes = []
    checked = 0

    failures.concat(quiet_failures(receipt, require_quiet: options.fetch(:require_quiet, true)))
    if options[:verify_aggregation]
      failures.concat(verify_aggregation_failures(receipt))
    end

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
      if candidate[:input_kind] && candidate[:input_kind] != "large" &&
         !(language_budget.dig("input_kinds", candidate[:input_kind]).is_a?(Hash))
        notes << "#{candidate[:label]}: no explicit #{candidate[:input_kind]} budget; using language defaults"
      end
      if candidate[:streaming] && !budget.key?("max_ttft_ms") && !budget.key?("max_total_ms")
        notes << "#{candidate[:label]}: no streaming budget entry; skipped"
        next
      end

      if candidate[:streaming]
        candidate_failures, candidate_notes, metrics = evaluate_streaming(
          candidate, budget, strict_metrics: options[:strict_metrics]
        )
      else
        candidate_failures, candidate_notes, metrics = evaluate(
          candidate, budget, strict_metrics: options[:strict_metrics]
        )
      end
      failures.concat(candidate_failures)
      notes.concat(candidate_notes)
      checked += 1
      if candidate_failures.empty?
        summary = if candidate[:streaming]
                    ["ttft #{(metrics['ttft_ms'] || 0).round(2)}ms",
                     "total #{(metrics['total_ms'] || 0).round(2)}ms"]
                  else
                    ["median #{(metrics['median_ms'] || 0).round(2)}ms"]
                  end
        summary << "p95 #{(metrics['p95_ms'] || 0).round(2)}ms" if budget["max_p95_ms"]
        summary << "MB/s #{(metrics['mb_per_second'] || 0).round(4)}" if budget["min_mb_per_second"]
        summary << "tokens/s #{(metrics['tokens_per_second'] || 0).round(2)}" if budget["min_tokens_per_second"]
        summary << "RSS #{(metrics['peak_rss_bytes'] || 0).to_i}B" if budget["max_peak_rss_bytes"] && metrics["peak_rss_bytes"]
        if budget["max_wasm_linear_memory_bytes"] && metrics["wasm_linear_memory_bytes"]
          summary << "wasm #{(metrics['wasm_linear_memory_bytes'] || 0).to_i}B"
        end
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
