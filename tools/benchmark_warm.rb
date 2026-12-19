#!/usr/bin/env ruby
# frozen_string_literal: true

# Warm in-process benchmark: compares the Rust engine (tokenize_bench example,
# lexicon loaded once, warmed up, repeated tokenize samples in-process) against
# the Pygments and Rouge reference lexers measured in-process on the shared
# competitive corpus inputs. Records receipts/benchmark-warm.json with medians,
# samples, input metadata and speedups.

require "digest"
require "etc"
require "json"
require "open3"
require "optparse"
require "time"

module WarmBenchmark
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_LANGUAGES = %w[json markdown adoc ruby python].freeze
  # Installed Pygments/Rouge have no AsciiDoc lexer.
  NO_REFERENCE = %w[adoc].freeze

  PYGMENTS_SCRIPT = <<~'PY'
    import json, sys, time
    import pygments
    from pygments.lexers import get_lexer_by_name
    name, input_path, iterations, warmup = sys.argv[1:5]
    input_text = open(input_path, newline="").read()
    lexer = get_lexer_by_name(name)
    n = int(iterations); w = int(warmup)
    for _ in range(w):
        list(lexer.get_tokens(input_text))
    samples = []; tokens = 0
    for _ in range(n):
        t0 = time.perf_counter()
        tokens = len(list(lexer.get_tokens(input_text)))
        samples.append((time.perf_counter() - t0) * 1000.0)
    print(json.dumps({"engine": "pygments-" + pygments.__version__, "lexer": lexer.name,
      "runtime": "python", "samples_ms": samples, "tokens": tokens,
      "input_bytes": len(input_text.encode())}))
  PY

  ROUGE_SCRIPT = <<~'RB'
    require "json"
    require "rouge"
    tag, input_path, iterations, warmup = ARGV
    input = File.read(input_path)
    lexer = Rouge::Lexer.find(tag)
    raise "no Rouge lexer for tag #{tag}" unless lexer
    n = iterations.to_i; w = warmup.to_i
    w.times { lexer.lex(input).to_a }
    samples = []; tokens = 0
    n.times do
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      tokens = lexer.lex(input).to_a.size
      samples << ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0)
    end
    puts JSON.generate({"engine" => "rouge-#{Rouge.version}", "lexer" => lexer.tag,
      "runtime" => "ruby #{RUBY_VERSION}", "samples_ms" => samples, "tokens" => tokens,
      "input_bytes" => input.bytesize})
  RB

  module_function

  def median(values)
    sorted = values.map(&:to_f).sort
    return 0.0 if sorted.empty?

    middle = sorted.length / 2
    sorted.length.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  def round(value, digits = 4)
    value.to_f.round(digits)
  end

  def enrich(record)
    samples = record.fetch("samples_ms").map(&:to_f)
    med = median(samples)
    record.merge(
      "iterations" => samples.length,
      "samples_ms" => samples.map { |value| round(value) },
      "median_ms" => round(med),
      "min_ms" => round(samples.min),
      "max_ms" => round(samples.max)
    )
  end

  def run_json(*command)
    stdout, stderr, status = Open3.capture3(*command)
    raise "#{command.first(2).join(' ')} failed: #{stderr.lines.first.to_s.strip}" unless status.success?

    JSON.parse(stdout)
  end

  def measure_rust(bin, grammar, classification, language, input_path, iterations, warmup)
    enrich(run_json(bin, "--grammar", grammar, "--classification", classification,
                    "--language", language, "--input", input_path,
                    "--iterations", iterations.to_s, "--warmup", warmup.to_s)
      .merge("method" => "in_process_warm"))
  end

  def measure_pygments(tag, input_path, iterations, warmup)
    enrich(run_json("python3", "-c", PYGMENTS_SCRIPT, tag, input_path,
                    iterations.to_s, warmup.to_s))
  end

  def measure_rouge(tag, input_path, iterations, warmup)
    enrich(run_json("ruby", "-e", ROUGE_SCRIPT, tag, input_path,
                    iterations.to_s, warmup.to_s))
  end

  def parse_args(argv)
    options = {
      bin: File.join(ROOT, "..", "semalume-rs", "target", "release", "examples", "tokenize_bench"),
      out: File.join(ROOT, "receipts", "benchmark-warm.json"),
      artifacts: File.join(ROOT, "..", "build", "artifacts"),
      input_dir: File.join(ROOT, "benchmarks", "competitive"),
      languages: DEFAULT_LANGUAGES,
      iterations: 15,
      warmup: 3,
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--out FILE") { |value| options[:out] = value }
      parser.on("--artifacts DIR") { |value| options[:artifacts] = value }
      parser.on("--input-dir DIR") { |value| options[:input_dir] = value }
      parser.on("--languages LIST", Array) { |value| options[:languages] = value }
      parser.on("--iterations N", Integer) { |value| options[:iterations] = value }
      parser.on("--warmup N", Integer) { |value| options[:warmup] = value }
    end.parse!(argv)
    options
  end

  def run(options)
    raise "missing tokenize_bench binary #{options[:bin]}" unless File.executable?(options[:bin])

    entries = {}
    skipped = {}
    options[:languages].each do |language|
      grammar = File.join(options[:artifacts], "languages", language, "#{language}.parg.json")
      classification = File.join(options[:artifacts], "languages", language, "#{language}.smls.json")
      input_path = %w[large corpus].map { |kind| File.join(options[:input_dir], "#{language}-#{kind}.txt") }.find { |path| File.file?(path) }
      unless File.file?(grammar) && File.file?(classification) && input_path
        skipped[language] = "artifacts or input unavailable"
        next
      end

      entry = {
        "input" => {
          "path" => input_path.delete_prefix("#{ROOT}/"),
          "bytes" => File.size(input_path),
          "sha256" => Digest::SHA256.file(input_path).hexdigest,
        },
        "rust" => measure_rust(options[:bin], grammar, classification, language, input_path, options[:iterations], options[:warmup]),
      }
      unless NO_REFERENCE.include?(language)
        begin
          entry["pygments"] = measure_pygments(language, input_path, options[:iterations], options[:warmup])
        rescue StandardError => e
          skipped["#{language}/pygments"] = e.message
        end
        begin
          entry["rouge"] = measure_rouge(language, input_path, options[:iterations], options[:warmup])
        rescue StandardError => e
          skipped["#{language}/rouge"] = e.message
        end
      end
      speedups = {}
      speedups["vs_pygments"] = round(entry["pygments"]["median_ms"] / entry["rust"]["median_ms"], 3) if entry["pygments"]
      speedups["vs_rouge"] = round(entry["rouge"]["median_ms"] / entry["rust"]["median_ms"], 3) if entry["rouge"]
      entry["speedups"] = speedups
      entries[language] = entry
    end

    receipt = {
      "kind" => "semalume.warm-benchmark-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/benchmark_warm.rb",
      "measured_at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
      "machine" => {
        "os" => "#{Etc.uname[:sysname]} #{Etc.uname[:release]} #{Etc.uname[:machine]}",
        "cpu_count" => Etc.nprocessors,
        "ruby_version" => RUBY_VERSION,
      },
      "methodology" => "in-process warm tokenization: lexicon/lexer loaded once, warmed up, repeated samples measured; Rust engine via examples/tokenize_bench, Pygments (python3) and Rouge (ruby) in-process on the same shared corpus input.",
      "iterations" => options[:iterations],
      "warmup" => options[:warmup],
      "languages" => entries,
      "skipped" => skipped,
    }
    require "fileutils"
    FileUtils.mkdir_p(File.dirname(options[:out]))
    File.write(options[:out], JSON.pretty_generate(receipt) + "\n")
    entries.each do |language, entry|
      puts "#{language}: rust=#{entry['rust']['median_ms']}ms " \
           "pygments=#{entry.dig('pygments', 'median_ms')}ms " \
           "rouge=#{entry.dig('rouge', 'median_ms')}ms " \
           "speedups=#{entry['speedups']}"
    end
    receipt
  end

  def main(argv)
    run(parse_args(argv))
    0
  end
end

exit(WarmBenchmark.main(ARGV)) if $PROGRAM_NAME == __FILE__
