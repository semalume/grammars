#!/usr/bin/env ruby
# frozen_string_literal: true

# Warm in-process benchmark: compares the Rust engine (tokenize_bench Auto
# backend — embedded compiled plan when available, interpreter fallback — and
# optionally the explicit compiled-plan path via compiled_bench) against the
# Pygments and Rouge reference lexers measured in-process on the shared
# competitive corpus inputs. Records receipts/benchmark-warm.json with
# percentiles, throughput, peak RSS, load-average/quiet-host metadata,
# methodology labels, input metadata and speedups.

require "digest"
require "etc"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "time"

require_relative "benchmark_competitive"

module WarmBenchmark
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_LANGUAGES = CompetitiveBenchmark::DEFAULT_LANGUAGES.dup.freeze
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
    record.merge!(
      "iterations" => samples.length,
      "samples_ms" => samples.map { |value| round(value) },
      "median_ms" => round(med),
      "p50_ms" => round(CompetitiveBenchmark.percentile(samples, 0.50)),
      "p95_ms" => round(CompetitiveBenchmark.percentile(samples, 0.95)),
      "p99_ms" => round(CompetitiveBenchmark.percentile(samples, 0.99)),
      "min_ms" => round(samples.min),
      "max_ms" => round(samples.max)
    )
    bytes = record["input_bytes"]
    if bytes.is_a?(Numeric) && !bytes.zero?
      record.merge!(CompetitiveBenchmark.throughput_metrics(bytes: bytes, tokens: record["tokens"],
                                                             median_ms: med))
    end
    memory = record["peak_rss_bytes"] || record["rss_bytes"]
    if memory.is_a?(Numeric) && memory.positive?
      record["memory_bytes"] = memory
      record["memory_kind"] = record["peak_rss_bytes"] ? "peak_rss" : "rss_snapshot"
    end
    record
  end

  def run_json_with_resources(*command, env: {})
    stdout, stderr, status, resources = CompetitiveBenchmark.run_with_resources(*command, env: env)
    raise "#{command.first(2).join(' ')} failed: #{CompetitiveBenchmark.first_line(stderr)}" unless status.success?

    [JSON.parse(stdout), resources]
  end

  def measure_rust(bin, grammar, classification, language, input_path, iterations, warmup)
    record, resources = run_json_with_resources(
      bin, "--grammar", grammar, "--classification", classification,
      "--language", language, "--input", input_path,
      "--iterations", iterations.to_s, "--warmup", warmup.to_s
    )
    record["engine"] = "semalume-rs-in-process"
    CompetitiveBenchmark.apply_method!(record, method: "in_process_warm", backend: "auto")
    record["note"] = "Auto backend: registered/embedded compiled plan when available, interpreter fallback."
    CompetitiveBenchmark.attach_resources(record, resources)
    enrich(record)
  end

  def measure_rust_compiled(bin, grammar, classification, language, plan_path, input_path,
                            iterations, warmup, plan_meta)
    stdout, stderr, status, resources = CompetitiveBenchmark.run_with_resources(
      bin, "--language", language, "--grammar", grammar, "--classification", classification,
      "--plan", plan_path, "--input", input_path, "--iterations", iterations.to_s, "--warmup", warmup.to_s
    )
    raise "compiled_bench failed: #{CompetitiveBenchmark.first_line(stderr)}" unless status.success?

    parsed = JSON.parse(stdout)
    record = {
      "engine" => "semalume-rs-compiled",
      "kind" => "highlighter",
      "samples_ms" => Array(parsed.dig("compiled_tokenize", "samples_ms")),
      "tokens" => parsed["tokens"],
      "diagnostics" => parsed["diagnostics"],
      "input_bytes" => parsed["input_bytes"],
      "speedup_interpreter_over_compiled_p50" => parsed["speedup_p50"],
      "plan_load_ms" => parsed.dig("plan_load", "p50_ms"),
      "parse_phase_ms" => parsed.dig("compiled_parse_phase", "p50_ms"),
      "binding_phase_ms" => parsed.dig("compiled_binding_phase", "p50_ms"),
    }
    CompetitiveBenchmark.apply_method!(record, method: "in_process_warm", backend: "compiled",
                                       plan: plan_meta)
    CompetitiveBenchmark.attach_resources(record, resources)
    enrich(record)
  end

  def measure_pygments(tag, input_path, iterations, warmup)
    record, resources = run_json_with_resources("python3", "-c", PYGMENTS_SCRIPT, tag, input_path,
                                                iterations.to_s, warmup.to_s)
    CompetitiveBenchmark.apply_method!(record, method: "in_process_warm", backend: "python")
    CompetitiveBenchmark.attach_resources(record, resources)
    enrich(record)
  end

  def measure_rouge(tag, input_path, iterations, warmup)
    record, resources = run_json_with_resources("ruby", "-e", ROUGE_SCRIPT, tag, input_path,
                                                iterations.to_s, warmup.to_s)
    CompetitiveBenchmark.apply_method!(record, method: "in_process_warm", backend: "ruby")
    CompetitiveBenchmark.attach_resources(record, resources)
    enrich(record)
  end

  def parse_args(argv)
    options = {
      bin: File.join(ROOT, "..", "semalume-rs", "target", "release", "examples", "tokenize_bench"),
      compiled_bin: File.join(ROOT, "..", "semalume-rs", "target", "release", "examples", "compiled_bench"),
      plan_dir: File.join(ROOT, "..", "semalume-rs", "src", "compiled", "plans"),
      out: File.join(ROOT, "receipts", "benchmark-warm.json"),
      artifacts: File.join(ROOT, "..", "build", "artifacts"),
      input_dir: File.join(ROOT, "benchmarks", "competitive"),
      languages: DEFAULT_LANGUAGES,
      iterations: 15,
      warmup: 3,
      require_quiet: false,
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/benchmark_warm.rb [options]"
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--compiled-bin PATH") { |value| options[:compiled_bin] = value }
      parser.on("--plan-dir DIR") { |value| options[:plan_dir] = value }
      parser.on("--out FILE") { |value| options[:out] = value }
      parser.on("--artifacts DIR") { |value| options[:artifacts] = value }
      parser.on("--input-dir DIR") { |value| options[:input_dir] = value }
      parser.on("--languages LIST", Array) { |value| options[:languages] = value }
      parser.on("--iterations N", Integer) { |value| options[:iterations] = value }
      parser.on("--warmup N", Integer) { |value| options[:warmup] = value }
      parser.on("--require-quiet", "Fail instead of writing a receipt on a contended host") do
        options[:require_quiet] = true
      end
    end.parse!(argv)
    options
  end

  def run(options)
    raise "missing tokenize_bench binary #{options[:bin]}" unless File.executable?(options[:bin])
    raise "--iterations must be positive" unless options[:iterations].positive?
    raise "--warmup must be non-negative" unless options[:warmup] >= 0

    load_samples = []
    sample_load = lambda do |phase|
      value = CompetitiveBenchmark.load_average_value
      load_samples << { "phase" => phase, "load_average" => value }
      value
    end
    load_start = sample_load.call("start")

    entries = {}
    skipped = {}
    plan_dir = File.expand_path(options[:plan_dir])
    options[:languages].each do |language|
      grammar = File.join(options[:artifacts], "languages", language, "#{language}.parg.json")
      classification = File.join(options[:artifacts], "languages", language, "#{language}.smls.json")
      input_path = %w[large corpus].map { |kind| File.join(options[:input_dir], "#{language}-#{kind}.txt") }.find { |path| File.file?(path) }
      unless File.file?(grammar) && File.file?(classification) && input_path
        skipped[language] = "artifacts or input unavailable"
        next
      end

      plan_path = CompetitiveBenchmark.resolve_plan_path(
        { plan_dir: plan_dir, compiled_dir: nil, artifacts_dir: options[:artifacts] }, language
      )
      plan_meta = CompetitiveBenchmark.plan_metadata(plan_path, File.expand_path("..", ROOT))

      entry = {
        "input" => {
          "path" => input_path.delete_prefix("#{ROOT}/"),
          "bytes" => File.size(input_path),
          "sha256" => Digest::SHA256.file(input_path).hexdigest,
        },
        "rust" => measure_rust(options[:bin], grammar, classification, language, input_path, options[:iterations], options[:warmup]),
      }
      if plan_path && options[:compiled_bin] && File.executable?(options[:compiled_bin])
        begin
          entry["rust_compiled"] = measure_rust_compiled(
            options[:compiled_bin], grammar, classification, language, plan_path, input_path,
            options[:iterations], options[:warmup], plan_meta
          )
        rescue StandardError => e
          skipped["#{language}/rust_compiled"] = CompetitiveBenchmark.first_line(e.message)
        end
      elsif plan_path.nil?
        skipped["#{language}/rust_compiled"] = "no compiled plan found"
      else
        skipped["#{language}/rust_compiled"] = "compiled_bench example binary is not built"
      end

      unless NO_REFERENCE.include?(language)
        begin
          entry["pygments"] = measure_pygments(language, input_path, options[:iterations], options[:warmup])
        rescue StandardError => e
          skipped["#{language}/pygments"] = CompetitiveBenchmark.first_line(e.message)
        end
        begin
          entry["rouge"] = measure_rouge(language, input_path, options[:iterations], options[:warmup])
        rescue StandardError => e
          skipped["#{language}/rouge"] = CompetitiveBenchmark.first_line(e.message)
        end
      end
      speedups = {}
      speedups["vs_pygments"] = round(entry["pygments"]["median_ms"] / entry["rust"]["median_ms"], 3) if entry["pygments"]
      speedups["vs_rouge"] = round(entry["rouge"]["median_ms"] / entry["rust"]["median_ms"], 3) if entry["rouge"]
      entry["speedups"] = speedups
      if entry["rust_compiled"]
        compiled_speedups = {}
        compiled_speedups["vs_pygments"] = round(entry["pygments"]["median_ms"] / entry["rust_compiled"]["median_ms"], 3) if entry["pygments"]
        compiled_speedups["vs_rouge"] = round(entry["rouge"]["median_ms"] / entry["rust_compiled"]["median_ms"], 3) if entry["rouge"]
        entry["speedups_compiled"] = compiled_speedups
      end
      entries[language] = entry
    end

    load_end = sample_load.call("end")
    quiet = CompetitiveBenchmark.quiet_host_from_samples?(load_samples, Etc.nprocessors)
    load_peak = load_samples.filter_map { |sample| sample["load_average"]&.first }.max
    receipt = {
      "kind" => "semalume.warm-benchmark-receipt",
      "schema_version" => "1.1.0",
      "tool" => "grammars/tools/benchmark_warm.rb",
      "measured_at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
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
      "methodology" => "in-process warm tokenization: lexicon/lexer loaded once, warmed up, repeated samples measured; Rust engine via examples/tokenize_bench (Auto backend: embedded compiled plan when available, interpreter fallback) and optionally examples/compiled_bench (explicit compiled plan), Pygments (python3) and Rouge (ruby) in-process on the same shared corpus input. Latency percentiles, MB/s, tokens/s, peak RSS from /usr/bin/time and method labels are recorded per record.",
      "methodology_labels" => CompetitiveBenchmark::METHODS,
      "iterations" => options[:iterations],
      "warmup" => options[:warmup],
      "languages" => entries,
      "skipped" => skipped,
      "limitations" => [
        "Warm in-process timings exclude process startup and artifact loading; the Auto backend uses embedded compiled plans when available and falls back to the PARG interpreter.",
        "Peak RSS comes from /usr/bin/time when available; per-allocation memory is not measured.",
        "Different engines count tokens differently; throughput ratios are timing ratios, not token-parity claims.",
      ],
      "waiver_or_plan" => {
        "status" => quiet ? "documented" : "documented_contended_host",
        "quiet_host" => quiet,
        "details" => "Ratios are reference median_ms / Semalume median_ms. Timings are only trustworthy on a quiet host; rerun with --require-quiet before publishing budgets.",
      },
    }
    FileUtils.mkdir_p(File.dirname(options[:out]))
    if options[:require_quiet] && !quiet
      raise "host is not quiet (load #{load_start&.first} -> #{load_end&.first}, peak #{load_peak}, threshold #{receipt.dig('machine', 'quiet_threshold')}); rerun on an uncontended host"
    end
    File.write(options[:out], JSON.pretty_generate(receipt) + "\n")
    entries.each do |language, entry|
      puts "#{language}: rust=#{entry['rust']['median_ms']}ms " \
           "compiled=#{entry.dig('rust_compiled', 'median_ms')}ms " \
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
