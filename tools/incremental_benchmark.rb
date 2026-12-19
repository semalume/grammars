#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs the semalume-rs incremental_bench example on a synthetic large JSON
# document (single mid-document edit) and records
# receipts/incremental-benchmark.json: full tokenize/open vs incremental
# change + retained CST, diagnostics memo, semantic-token delta, engine stats
# and a tree-sitter-json incremental parse baseline.

require "json"
require "open3"
require "optparse"
require "tempfile"

module IncrementalBenchmark
  ROOT = File.expand_path("..", __dir__)

  module_function

  def parse_args(argv)
    options = {
      bin: File.join(ROOT, "..", "semalume-rs", "target", "release", "examples", "incremental_bench"),
      out: File.join(ROOT, "receipts", "incremental-benchmark.json"),
      items: 300,
      trials: 7,
      language: "json",
      grammar: File.join(ROOT, "..", "build", "artifacts", "languages", "json", "json.parg.json"),
      classification: File.join(ROOT, "..", "build", "artifacts", "languages", "json", "json.smls.json"),
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--out FILE") { |value| options[:out] = value }
      parser.on("--items N", Integer) { |value| options[:items] = value }
      parser.on("--trials N", Integer) { |value| options[:trials] = value }
      parser.on("--language ID") { |value| options[:language] = value }
      parser.on("--grammar PATH") { |value| options[:grammar] = value }
      parser.on("--classification PATH") { |value| options[:classification] = value }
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

  def main(argv)
    options = parse_args(argv)
    unless File.executable?(options[:bin])
      raise "missing benchmark binary #{options[:bin]}; build with: cargo build --release --example incremental_bench (in semalume-rs)"
    end

    text = synthetic_document(options[:items])
    Tempfile.create(["incremental-bench", ".json"]) do |file|
      file.write(text)
      file.flush
      stdout, stderr, status = Open3.capture3(
        options[:bin],
        "--grammar", options[:grammar],
        "--classification", options[:classification],
        "--language", options[:language],
        "--input", file.path,
        "--trials", options[:trials].to_s
      )
      raise "incremental benchmark failed: #{stderr}" unless status.success?

      result = JSON.parse(stdout)
      receipt = {
        "kind" => "semalume.incremental-benchmark-receipt",
        "schema_version" => "1.0.0",
        "tool" => "grammars/tools/incremental_benchmark.rb",
        "measured_at" => Time.now.utc.strftime("%Y-%m-%d"),
        "methodology" => "median wall-clock over repeated trials on a synthetic 300-item JSON document with a single mid-document edit; full-open includes tokenize + CST shape parse; tree-sitter-json full/incremental parse on the same text and edit as the incremental baseline.",
        "result" => result,
      }
      require "fileutils"
      FileUtils.mkdir_p(File.dirname(options[:out]))
      File.write(options[:out], JSON.pretty_generate(receipt) + "\n")
      puts "wrote #{options[:out]}: full_tokenize=#{result['full_tokenize_ms']}ms " \
           "incremental_change=#{result['incremental_change_ms']}ms delta=#{result['semantic_delta_ms']}ms " \
           "tree_sitter_incremental=#{result.dig('tree_sitter_baseline', 'incremental_parse_ms')}ms"
    end
    0
  end
end

exit(IncrementalBenchmark.main(ARGV)) if $PROGRAM_NAME == __FILE__
