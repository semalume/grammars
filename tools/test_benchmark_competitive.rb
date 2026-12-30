#!/usr/bin/env ruby
# frozen_string_literal: true

require "tmpdir"
require_relative "benchmark_competitive"
require_relative "lib/data_support"

def assert(condition, message)
  raise message unless condition
end

values = [5, 1, 3, 2, 4]
assert(CompetitiveBenchmark.percentile(values, 0.5) == 3.0, "p50 interpolation failed")
assert(CompetitiveBenchmark.percentile(values, 0.95).round(4) == 4.8, "p95 interpolation failed")
assert(CompetitiveBenchmark.percentile(values, 0.99).round(4) == 4.96, "p99 interpolation failed")

darwin = <<~TEXT
        0.10 real         0.20 user         0.30 sys
            1234  maximum resident set size
TEXT
darwin_sample = CompetitiveBenchmark.parse_time_output(darwin, darwin: true)
assert(darwin_sample["cpu_ms"] == 500.0, "darwin cpu parse failed: #{darwin_sample.inspect}")
assert(darwin_sample["peak_rss_bytes"] == 1234, "darwin rss parse failed: #{darwin_sample.inspect}")

linux = <<~TEXT
        User time (seconds): 0.20
        System time (seconds): 0.30
        Maximum resident set size (kbytes): 2048
TEXT
linux_sample = CompetitiveBenchmark.parse_time_output(linux, darwin: false)
assert(linux_sample["cpu_ms"] == 500.0, "linux cpu parse failed: #{linux_sample.inspect}")
assert(linux_sample["peak_rss_bytes"] == 2_097_152, "linux rss parse failed: #{linux_sample.inspect}")

assert(CompetitiveBenchmark.quiet_host?([1.0, 1.0, 1.0], [1.0, 1.0, 1.0], 10), "quiet host not detected")
assert(!CompetitiveBenchmark.quiet_host?([9.0, 1.0, 1.0], [1.0, 1.0, 1.0], 10), "contended host not detected")
assert(
  CompetitiveBenchmark.quiet_host_from_samples?(
    [{ "phase" => "start", "load_average" => [1.0, 1.0, 1.0] },
     { "phase" => "end", "load_average" => [4.0, 2.0, 2.0] }],
    10
  ),
  "quiet host samples not detected"
)
assert(
  !CompetitiveBenchmark.quiet_host_from_samples?(
    [{ "phase" => "start", "load_average" => [1.0, 1.0, 1.0] },
     { "phase" => "longest", "load_average" => [9.0, 2.0, 2.0] }],
    10
  ),
  "contended host samples not detected"
)
assert(CompetitiveBenchmark::TREE_SITTER_LANGUAGES.include?("javascript"), "javascript Tree-sitter baseline missing")
assert(CompetitiveBenchmark::TREE_SITTER_LANGUAGES.include?("markdown"), "markdown Tree-sitter baseline missing")
assert(!CompetitiveBenchmark::TREE_SITTER_LANGUAGES.include?("adoc"), "adoc should be an explicit Tree-sitter skip")
assert(CompetitiveBenchmark::DEFAULT_LANGUAGES.length >= 15, "default language coverage was not expanded")
%w[xml yaml sql rust java c cpp go typescript].each do |language|
  assert(CompetitiveBenchmark::DEFAULT_LANGUAGES.include?(language), "default languages missing #{language}")
end

# enrich: percentiles, throughput and memory fallback
enriched = CompetitiveBenchmark.enrich({ "samples_ms" => [10, 20, 30, 40, 50], "tokens" => 1000 }, bytes: 10_000)
assert(enriched["iterations"] == 5, "enrich iterations failed")
assert(enriched["median_ms"] == 30.0, "enrich median failed")
assert(enriched["p50_ms"] == 30.0, "enrich p50 failed")
assert(enriched["p95_ms"] == 48.0, "enrich p95 failed")
assert(enriched["p99_ms"] == 49.6, "enrich p99 failed")
assert(enriched["mb_per_second"] == 0.3333, "enrich mb_per_second failed: #{enriched['mb_per_second']}")
assert(enriched["tokens_per_second"] == 33_333.33, "enrich tokens_per_second failed: #{enriched['tokens_per_second']}")

empty = CompetitiveBenchmark.enrich({ "samples_ms" => [], "tokens" => 0 }, bytes: 10)
assert(empty["median_ms"] == 0.0 && empty["min_ms"] == 0.0, "empty enrich should not raise")
assert(empty["mb_per_second"].nil?, "empty enrich throughput should be nil")

rss_fallback = CompetitiveBenchmark.enrich({ "samples_ms" => [1.0], "rss_bytes" => 1234 }, bytes: 100)
assert(rss_fallback["memory_bytes"] == 1234, "rss fallback memory failed")
assert(rss_fallback["memory_kind"] == "rss_snapshot", "rss fallback memory kind failed")
peak_wins = CompetitiveBenchmark.enrich(
  { "samples_ms" => [1.0], "rss_bytes" => 1234, "peak_rss_bytes" => 2345 }, bytes: 100
)
assert(peak_wins["memory_bytes"] == 2345, "peak RSS should win over rss snapshot")
assert(peak_wins["memory_kind"] == "peak_rss", "peak RSS memory kind failed")
assert(
  CompetitiveBenchmark.enrich({ "samples_ms" => [1.0], "cpu_ms" => "12.50" }, bytes: 10)["cpu_ms"] == 12.5,
  "string cpu_ms was not normalized"
)

method_record = { "kind" => "highlighter" }
CompetitiveBenchmark.apply_method!(method_record, method: "in_process_warm", backend: "compiled",
                                   includes_process_startup: false, includes_artifact_load: false,
                                   includes_output_serialization: false, plan: { "path" => "plan.json" })
assert(method_record["method"] == "in_process_warm", "method label missing")
assert(method_record["method_class"] == "in_process_warm.compiled.highlighter", "method class wrong")
assert(method_record["plan"] == { "path" => "plan.json" }, "plan metadata missing")

resource_record = { "method" => "in_process_warm", "cpu_ms" => 3.5 }
CompetitiveBenchmark.attach_resources(resource_record,
                                      { "cpu_ms" => 99.0, "peak_rss_bytes" => 777, "method" => "usr_bin_time" })
assert(resource_record["method"] == "in_process_warm", "attach_resources clobbered method")
assert(resource_record["cpu_ms"] == 3.5, "attach_resources clobbered existing cpu_ms")
assert(resource_record["peak_rss_bytes"] == 777, "attach_resources peak RSS missing")
assert(resource_record["resource_method"] == "usr_bin_time", "attach_resources resource method missing")

# comparison framing: only in-process warm tokenizer/highlighter pairs are fair
semalume = { "kind" => "highlighter", "method" => "in_process_warm",
             "method_class" => "in_process_warm.compiled.highlighter", "median_ms" => 10.0 }
pygments = { "kind" => "lexer", "method" => "in_process_warm",
             "method_class" => "in_process_warm.python.lexer", "median_ms" => 30.0 }
parser = { "kind" => "parser", "method" => "in_process_warm",
           "method_class" => "in_process_warm.native.parser", "median_ms" => 20.0 }
cli = { "kind" => "highlighter", "method" => "fresh_process_per_run",
        "method_class" => "fresh_process_per_run.auto.highlighter", "median_ms" => 5.0 }

fair_comparison = CompetitiveBenchmark.comparison_for(semalume, pygments)
assert(fair_comparison["ratio"] == 3.0, "comparison ratio failed")
assert(fair_comparison["method_match"] && fair_comparison["comparable"], "in-process tokenizer pair should be comparable")
assert(!fair_comparison["same_kind"], "lexer vs highlighter same_kind should be false")

parser_comparison = CompetitiveBenchmark.comparison_for(semalume, parser)
assert(!parser_comparison["comparable"], "parser baseline must not be comparable")
assert(!parser_comparison["workload_family_match"], "parser workload family should differ")

cli_comparison = CompetitiveBenchmark.comparison_for(cli, pygments)
assert(!cli_comparison["method_match"] && !cli_comparison["comparable"], "fresh-process pair must not be comparable")

entry = {
  "semalume_rust_cli" => cli,
  "semalume_rs_compiled" => semalume,
  "semalume_rs_in_process" => semalume.merge("backend" => "auto"),
  "pygments" => pygments,
  "tree_sitter" => parser,
}
computed = CompetitiveBenchmark.compute_speedups(entry)
assert(computed.dig("basis", "engine") == "semalume_rs_compiled", "primary basis engine should prefer compiled")
assert(computed.dig("fair", "vs_pygments") == 3.0, "fair speedup vs pygments failed")
assert(computed.dig("by_engine", "semalume_rs_compiled", "non_comparable", "vs_tree_sitter", "comparable") == false,
       "parser ratio must be marked non-comparable")
assert(computed.dig("fresh_process_cli", "comparable_method") == false, "CLI speedups must be marked non-comparable")
assert(computed.dig("fresh_process_cli", "ratios", "vs_pygments", "comparable") == false,
       "CLI vs pygments must be marked non-comparable")

large_json, recipe = CompetitiveBenchmark.make_large_input("json", "{\"a\": 1}", 200)
assert(large_json.bytesize >= 200, "json large input too small")
assert(recipe["mode"] == "json_array_repetition", "json repetition recipe wrong")
assert(JSON.parse(large_json).is_a?(Array), "json large input is not valid JSON")

large_text, text_recipe = CompetitiveBenchmark.make_large_input("ruby", "puts 1", 100)
assert(large_text.end_with?("\n"), "text repetition should end with newline")
assert(text_recipe["mode"] == "text_repetition", "text repetition recipe wrong")

# plan discovery and metadata
Dir.mktmpdir do |dir|
  plan_path = File.join(dir, "demo.json")
  File.write(plan_path, JSON.generate({
    "kind" => "semalume.compiled-plan",
    "schema_version" => "1.0.0",
    "plan_format_version" => 1,
    "codegen_version" => "0.1.0",
    "main_language" => "demo",
    "sources" => [{ "language" => "demo" }],
  }))
  options = { plan_dir: dir, compiled_dir: nil, artifacts_dir: File.join(dir, "artifacts") }
  assert(CompetitiveBenchmark.resolve_plan_path(options, "demo") == plan_path, "plan resolution failed")
  assert(CompetitiveBenchmark.resolve_plan_path(options, "missing").nil?, "missing plan should resolve nil")
  meta = CompetitiveBenchmark.plan_metadata(plan_path, dir)
  assert(meta["main_language"] == "demo", "plan metadata main_language failed")
  assert(meta["source_languages"] == ["demo"], "plan metadata source_languages failed")
  assert(meta["sha256"].is_a?(String) && meta["sha256"].length == 64, "plan metadata sha256 failed")
end

# committed budget and receipt shapes validate against their schemas
root = File.expand_path("..", __dir__)
budgets = JSON.parse(File.read(File.join(root, "benchmarks", "perf-budgets.json")))
budget_errors = Semalume::DataSupport.schema_errors(budgets, File.join(root, "schema", "perf-budgets.schema.json"))
assert(budget_errors.empty?, "perf-budgets schema errors: #{budget_errors.join('; ')}")
receipt = JSON.parse(File.read(File.join(root, "receipts", "benchmark-competitive.json")))
receipt_errors = Semalume::DataSupport.schema_errors(receipt, File.join(root, "schema", "benchmark-competitive.schema.json"))
assert(receipt_errors.empty?, "competitive receipt schema errors: #{receipt_errors.join('; ')}")

new_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "schema_version" => "1.2.0",
  "tool" => "grammars/tools/benchmark_competitive.rb",
  "generated_at" => "2026-12-30T00:00:00Z",
  "machine" => {
    "os" => "test", "platform" => "test", "cpu_count" => 4,
    "quiet_host" => true, "quiet_threshold" => 2.0,
    "load_average_start" => [0.1, 0.1, 0.1], "load_average_end" => [0.1, 0.1, 0.1],
    "load_average_samples" => [{ "phase" => "start", "load_average" => [0.1, 0.1, 0.1] }],
  },
  "host" => {}, "artifacts" => {}, "methodology" => CompetitiveBenchmark.methodology_block,
  "config" => {}, "inputs" => {}, "plans" => {},
  "measurements" => { "tokenize" => {}, "concurrency" => {}, "cold_vs_warm" => nil,
                      "formatting" => nil, "runtimes_json" => nil },
  "speedups" => {}, "speedup_basis" => {}, "skipped" => {},
  "note" => "note", "limitations" => ["limitation"],
  "waiver_or_plan" => { "status" => "documented", "quiet_host" => true, "details" => "details" },
}
new_errors = Semalume::DataSupport.schema_errors(new_receipt, File.join(root, "schema", "benchmark-competitive.schema.json"))
assert(new_errors.empty?, "new competitive receipt schema errors: #{new_errors.join('; ')}")

python_error = "Traceback (most recent call last):\n  File \"x.py\", line 1\nTypeError: bad arguments\n"
assert(CompetitiveBenchmark.first_line(python_error).include?("TypeError"), "python error line selection failed")
assert(CompetitiveBenchmark.first_line("first\nsecond") == "first", "first_line fallback failed")

puts "benchmark competitive helpers ok"
