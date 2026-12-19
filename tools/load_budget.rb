#!/usr/bin/env ruby
# frozen_string_literal: true

# Measures the runtime PARG artifact load budget across the language build
# tree and writes receipts/load-budget.json: total and sample runtime artifact
# bytes (compile-time metadata stripped into <id>.parg.meta.json sidecars),
# sidecar sizes, and a tokenize load-time sample (median of repeated CLI
# invocations, which includes process start + artifact load).
#
# Optional baselines:
#   --baseline-json FILE     JSON {"sizes": {"<id>": <bytes>, ...}} captured
#                            before metadata stripping (for the reduction delta)
#   --baseline-receipt FILE  an existing load-budget receipt whose
#                            runtime_artifact.bytes becomes the baseline

require "json"
require "open3"
require "optparse"
require "tempfile"

module LoadBudget
  ROOT = File.expand_path("..", __dir__)

  module_function

  def parse_args(argv)
    options = {
      artifacts: File.join(ROOT, "..", "build", "artifacts"),
      out: File.join(ROOT, "receipts", "load-budget.json"),
      bin: File.join(ROOT, "..", "semalume-rs", "target", "release", "semalume-rs"),
      samples: %w[json express ruby],
      runs: 5,
      token_parity_verified: false,
    }
    OptionParser.new do |parser|
      parser.on("--artifacts DIR") { |value| options[:artifacts] = value }
      parser.on("--out FILE") { |value| options[:out] = value }
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--samples LIST", Array) { |value| options[:samples] = value }
      parser.on("--runs N", Integer) { |value| options[:runs] = value }
      parser.on("--baseline-json FILE") { |value| options[:baseline_json] = value }
      parser.on("--baseline-receipt FILE") { |value| options[:baseline_receipt] = value }
      parser.on("--token-parity-verified") { options[:token_parity_verified] = true }
    end.parse!(argv)
    options
  end

  def language_ids(artifacts_dir)
    Dir.children(File.join(artifacts_dir, "languages")).sort.select do |id|
      File.file?(File.join(artifacts_dir, "languages", id, "#{id}.parg.json"))
    end
  end

  def artifact_size(artifacts_dir, id)
    File.size(File.join(artifacts_dir, "languages", id, "#{id}.parg.json"))
  end

  def sidecar_size(artifacts_dir, id)
    path = File.join(artifacts_dir, "languages", id, "#{id}.parg.meta.json")
    File.file?(path) ? File.size(path) : 0
  end

  def median(values)
    sorted = values.sort
    return 0.0 if sorted.empty?

    middle = sorted.length / 2
    return sorted[middle].to_f if sorted.length.odd?

    (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  def sample_input(artifacts_dir, lang)
    cases_dir = File.join(ROOT, "languages", lang)
    cases_path = File.join(cases_dir, "corpus", "cases.json")
    if File.file?(cases_path)
      data = JSON.parse(File.read(cases_path))
      cases = data.is_a?(Hash) ? data["cases"] : data
      first = Array(cases).first
      return first["input"].to_s if first.is_a?(Hash) && first["input"]
    end
    ""
  rescue JSON::ParserError
    ""
  end

  def measure_tokenize_ms(bin, artifacts_dir, lang, runs)
    return nil unless File.executable?(bin)

    dir = File.join(artifacts_dir, "languages", lang)
    grammar = File.join(dir, "#{lang}.parg.json")
    classification = File.join(dir, "#{lang}.smls.json")
    return nil unless File.file?(grammar) && File.file?(classification)

    input = sample_input(artifacts_dir, lang)
    timings = []
    Tempfile.create(["load-budget", ".txt"]) do |file|
      file.write(input)
      file.flush
      runs.times do
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out, err, status = Open3.capture3(
          bin, "tokenize",
          "--grammar", grammar, "--classification", classification,
          "--input", file.path
        )
        raise "tokenize failed for #{lang}: #{err}" unless status.success?

        _ = out
        timings << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0
      end
    end
    median(timings).round(2)
  end

  def baseline_sizes(options)
    if options[:baseline_json] && File.file?(options[:baseline_json])
      data = JSON.parse(File.read(options[:baseline_json]))
      return data["sizes"] if data.is_a?(Hash) && data["sizes"].is_a?(Hash)
    end
    if options[:baseline_receipt] && File.file?(options[:baseline_receipt])
      data = JSON.parse(File.read(options[:baseline_receipt]))
      base = data.dig("runtime_artifact", "bytes")
      return { "_total" => base } if base.is_a?(Integer)
    end
    nil
  end

  def build(options)
    artifacts_dir = File.expand_path(options[:artifacts])
    ids = language_ids(artifacts_dir)
    raise "no language artifacts found under #{artifacts_dir}" if ids.empty?

    sizes = ids.to_h { |id| [id, artifact_size(artifacts_dir, id)] }
    sidecars = ids.to_h { |id| [id, sidecar_size(artifacts_dir, id)] }
    total = sizes.values.sum
    baseline = baseline_sizes(options)
    baseline_total = baseline ? (baseline["_total"] || nil) : nil
    if baseline && baseline_total.nil?
      baseline_total = ids.sum { |id| baseline[id].to_i }
    end

    samples = options[:samples].filter_map do |lang|
      next unless sizes.key?(lang)

      entry = {
        "language" => lang,
        "bytes" => sizes[lang],
        "cli_tokenize_ms" => measure_tokenize_ms(options[:bin], artifacts_dir, lang, options[:runs]),
      }
      if baseline && baseline[lang]
        entry["baseline_bytes"] = baseline[lang].to_i
        entry["reduction_ratio"] = (sizes[lang].to_f / baseline[lang].to_i).round(4) if baseline[lang].to_i.positive?
      end
      entry
    end

    receipt = {
      "kind" => "semalume.load-budget",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/load_budget.rb",
      "measured_at" => Time.now.utc.strftime("%Y-%m-%d"),
      "runtime_artifact" => {
        "files" => ids.length,
        "bytes" => total,
        "baseline_bytes" => baseline_total,
        "reduction_bytes" => baseline_total ? baseline_total - total : nil,
        "reduction_ratio" => baseline_total && baseline_total.to_i.positive? ? (total.to_f / baseline_total).round(4) : nil,
        "bytes_per_language_mean" => (total.to_f / ids.length).round(1),
      },
      "metadata_sidecar" => {
        "files" => sidecars.values.count(&:positive?),
        "bytes" => sidecars.values.sum,
        "stripped_fields" => %w[source docs tests lint],
      },
      "samples" => samples,
      "token_parity" => options[:token_parity_verified] ? {
        "verified" => true,
        "languages" => ids.length,
        "method" => "corpus token streams identical before/after metadata stripping",
      } : nil,
    }.compact

    require "fileutils"
    FileUtils.mkdir_p(File.dirname(options[:out]))
    File.write(options[:out], JSON.pretty_generate(receipt) + "\n")
    receipt
  end

  def main(argv)
    options = parse_args(argv)
    receipt = build(options)
    puts "wrote #{options[:out]}: runtime #{receipt['runtime_artifact']['bytes']} bytes across " \
         "#{receipt['runtime_artifact']['files']} language(s), sidecar #{receipt['metadata_sidecar']['bytes']} bytes"
    0
  end
end

exit(LoadBudget.main(ARGV)) if $PROGRAM_NAME == __FILE__
