#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs the semalume-rs incremental_bench example on a synthetic large JSON
# document (single mid-document edit) and records
# receipts/incremental-benchmark.json: full tokenize/open vs incremental
# change + retained CST, diagnostics memo, semantic-token delta, engine stats
# and a tree-sitter-json incremental parse baseline. Records input hashes,
# host load averages/quiet-host verdict, process peak RSS/CPU and methodology
# labels; --items-list runs several workload sizes in one receipt.

require "digest"
require "etc"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "tempfile"
require "time"

require_relative "benchmark_competitive"

module IncrementalBenchmark
  ROOT = File.expand_path("..", __dir__)

  METHOD_LABELS = {
    "full_tokenize_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => false,
      "note" => "lexicon loaded once before the timed loop; each trial times tokenize only",
    },
    "full_open_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => true,
      "note" => "each trial constructs an incremental engine (including lexicon artifact loading), opens the document, tokenizes and parses the CST shape",
    },
    "incremental_change_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => false,
      "note" => "engine opened before the timed single-edit change; measures windowed tokenization and the token-stream splice; the retained-CST splice is deferred until ensure_cst",
    },
    "incremental_cst_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => false,
      "note" => "ensure_cst after the edit on the already-open engine; materializes the deferred retained-CST splice when available",
    },
    "semantic_delta_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => false,
      "note" => "semantic-token delta after the edit on the already-open engine",
    },
    "tree_sitter_full_parse_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => false,
      "kind" => "parser",
      "note" => "tree-sitter-json full parse baseline; parser is created once",
    },
    "tree_sitter_incremental_parse_ms" => {
      "method" => "in_process_warm",
      "statistic" => "median",
      "includes_process_startup" => false,
      "includes_artifact_load" => false,
      "kind" => "parser",
      "note" => "tree-sitter-json reparse of the edited tree; initial parse happens before the timed edit reparse",
    },
  }.freeze

  module_function

  def parse_args(argv)
    options = {
      bin: File.join(ROOT, "..", "semalume-rs", "target", "release", "examples", "incremental_bench"),
      out: File.join(ROOT, "receipts", "incremental-benchmark.json"),
      items: 300,
      items_list: nil,
      trials: 7,
      language: "json",
      grammar: File.join(ROOT, "..", "build", "artifacts", "languages", "json", "json.parg.json"),
      classification: File.join(ROOT, "..", "build", "artifacts", "languages", "json", "json.smls.json"),
      require_quiet: false,
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/incremental_benchmark.rb [options]"
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--out FILE") { |value| options[:out] = value }
      parser.on("--items N", Integer) { |value| options[:items] = value }
      parser.on("--items-list LIST", "Comma-separated item counts (e.g. 100,300,1000)") do |value|
        options[:items_list] = value.split(",").map(&:strip).reject(&:empty?).map(&:to_i)
      end
      parser.on("--trials N", Integer) { |value| options[:trials] = value }
      parser.on("--language ID") { |value| options[:language] = value }
      parser.on("--grammar PATH") { |value| options[:grammar] = value }
      parser.on("--classification PATH") { |value| options[:classification] = value }
      parser.on("--require-quiet", "Fail instead of writing a receipt on a contended host") do
        options[:require_quiet] = true
      end
    end.parse!(argv)
    options
  end

  def synthetic_document(items)
    text = +"{\n  \"items\": [\n"
    items.times do |index|
      comma = index == items - 1 ? "" : ","
      flag = index.even? ? "true" : "false"
      text << "    {\"id\": #{index}, \"name\": \"value-#{index}\", \"flag\": #{flag}, \"tags\": [\"a\", \"b\"]}#{comma}\n"
    end
    text << "  ]\n}\n"
    text
  end

  def throughput(bytes, milliseconds)
    return nil unless milliseconds.is_a?(Numeric) && milliseconds.positive?

    ((bytes.to_f / 1_000_000.0) / (milliseconds / 1000.0)).round(4)
  end

  def run_workload(options, items)
    text = synthetic_document(items)
    result = nil
    resources = nil
    Tempfile.create(["incremental-bench", ".json"]) do |file|
      file.write(text)
      file.flush
      stdout, stderr, status, resources = CompetitiveBenchmark.run_with_resources(
        options[:bin],
        "--grammar", options[:grammar],
        "--classification", options[:classification],
        "--language", options[:language],
        "--input", file.path,
        "--trials", options[:trials].to_s
      )
      unless status.success?
        raise "incremental benchmark failed: #{CompetitiveBenchmark.first_line(stderr)}"
      end

      result = JSON.parse(stdout)
    end
    result["peak_rss_bytes"] = resources["peak_rss_bytes"] if resources && resources["peak_rss_bytes"]
    result["cpu_ms"] = resources["cpu_ms"] if resources && resources["cpu_ms"]
    result["resource_method"] = resources["method"] if resources && resources["method"]
    result["resource_scope"] = "whole incremental_bench process across all trials"
    result["full_tokenize_mb_per_second"] = throughput(text.bytesize, result["full_tokenize_ms"])
    result["full_open_mb_per_second"] = throughput(text.bytesize, result["full_open_ms"])
    result["incremental_change_mb_per_second"] = throughput(text.bytesize, result["incremental_change_ms"])
    result["methodology_labels"] = METHOD_LABELS
    {
      "items" => items,
      "input" => {
        "bytes" => text.bytesize,
        "lines" => text.lines.count,
        "sha256" => Digest::SHA256.hexdigest(text),
        "recipe" => "synthetic JSON document with #{items} items and a single mid-document edit replacing a quoted value",
      },
      "result" => result,
    }
  end

  def main(argv)
    options = parse_args(argv)
    unless File.executable?(options[:bin])
      raise "missing benchmark binary #{options[:bin]}; build with: cargo build --release --example incremental_bench (in semalume-rs)"
    end

    sizes = options[:items_list] && !options[:items_list].empty? ? options[:items_list] : [options[:items]]
    raise "--items-list values must be positive" if sizes.any? { |size| size <= 0 }

    load_samples = []
    sample_load = lambda do |phase|
      value = CompetitiveBenchmark.load_average_value
      load_samples << { "phase" => phase, "load_average" => value }
      value
    end
    load_start = sample_load.call("start")
    workloads = sizes.map { |items| run_workload(options, items) }
    load_end = sample_load.call("end")
    quiet = CompetitiveBenchmark.quiet_host_from_samples?(load_samples, Etc.nprocessors)
    load_peak = load_samples.filter_map { |sample| sample["load_average"]&.first }.max

    receipt = {
      "kind" => "semalume.incremental-benchmark-receipt",
      "schema_version" => "1.1.0",
      "tool" => "grammars/tools/incremental_benchmark.rb",
      "measured_at" => Time.now.utc.strftime("%Y-%m-%d"),
      "methodology" => "median wall-clock over repeated trials on synthetic JSON documents with a single mid-document edit; full-tokenize excludes artifact loading, while full-open constructs an engine (including lexicon loading) + tokenize + CST shape parse per trial; incremental change and delta reuse the already-open engine, and the retained-CST splice is materialized lazily in the separate incremental_cst measurement. tree-sitter-json full/incremental parse on the same text and edit is a parser baseline (not a tokenizer) and is labelled accordingly.",
      "methodology_labels" => METHOD_LABELS,
      "language" => options[:language],
      "trials" => options[:trials],
      "machine" => {
        "os" => "#{Etc.uname[:sysname]} #{Etc.uname[:release]} #{Etc.uname[:machine]}",
        "cpu_count" => Etc.nprocessors,
        "ruby_version" => RUBY_VERSION,
        "load_average_start" => load_start,
        "load_average_end" => load_end,
        "load_average_peak" => load_peak,
        "load_average_samples" => load_samples,
        "quiet_host" => quiet,
        "quiet_threshold" => CompetitiveBenchmark.quiet_load_threshold(Etc.nprocessors),
      },
      "workloads" => workloads,
      "result" => workloads.first["result"],
      "limitations" => [
        "The incremental workload is a synthetic JSON document generated by this tool; tree-sitter baseline uses the JSON grammar regardless of --language.",
        "Per-trial samples are summarized as p50/p95/p99/min/max latency percentiles; raw samples and per-allocation memory are not exposed by the example binary.",
        "Peak RSS comes from /usr/bin/time for the whole benchmark process; per-allocation memory is not measured.",
        "Timings are only trustworthy on a quiet host; load samples and quiet_host are recorded.",
      ],
      "waiver_or_plan" => {
        "status" => quiet ? "documented" : "documented_contended_host",
        "quiet_host" => quiet,
        "details" => "Median timings are recorded as-is. Rerun on an uncontended host with --require-quiet before publishing budgets; tree-sitter is a parser baseline and its ratios are not tokenizer parity claims.",
      },
    }
    FileUtils.mkdir_p(File.dirname(options[:out]))
    if options[:require_quiet] && !quiet
      raise "host is not quiet (load #{load_start&.first} -> #{load_end&.first}, peak #{load_peak}, threshold #{receipt.dig('machine', 'quiet_threshold')}); rerun on an uncontended host"
    end
    File.write(options[:out], JSON.pretty_generate(receipt) + "\n")
    workloads.each do |workload|
      result = workload["result"]
      puts "wrote #{options[:out]} (items=#{workload['items']}): " \
           "full_tokenize=#{result['full_tokenize_ms']}ms " \
           "incremental_change=#{result['incremental_change_ms']}ms delta=#{result['semantic_delta_ms']}ms " \
           "tree_sitter_incremental=#{result.dig('tree_sitter_baseline', 'incremental_parse_ms')}ms"
    end
    0
  end
end

exit(IncrementalBenchmark.main(ARGV)) if $PROGRAM_NAME == __FILE__
