#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

require_relative "benchmark_competitive"
require_relative "check_perf_budget"

def assert(condition, message)
  raise message unless condition
end

def capture_output
  previous_stdout = $stdout
  previous_stderr = $stderr
  stdout = StringIO.new
  stderr = StringIO.new
  $stdout = stdout
  $stderr = stderr
  yield
  [stdout.string, stderr.string]
ensure
  $stdout = previous_stdout
  $stderr = previous_stderr
end

# metric derivation from samples
metrics = CheckPerfBudget.metric_values(
  { "samples_ms" => [10, 20, 30, 40, 50], "tokens" => 1000 }, 10_000
)
assert(metrics["median_ms"] == 30.0, "median metric failed")
assert(metrics["p95_ms"].round(4) == 48.0, "p95 metric failed")
assert(metrics["p99_ms"].round(4) == 49.6, "p99 metric failed")
assert(metrics["mb_per_second"] == 0.3333, "mb_per_second metric failed")
assert(metrics["tokens_per_second"] == 33_333.33, "tokens_per_second metric failed")

precomputed = CheckPerfBudget.metric_values(
  { "median_ms" => 5.0, "p95_ms" => 9.0, "p99_ms" => 11.0, "mb_per_second" => 2.0,
    "tokens_per_second" => 300.0, "tokens" => 1500, "peak_rss_bytes" => 4096 }, 10_000
)
assert(precomputed["p95_ms"] == 9.0 && precomputed["peak_rss_bytes"] == 4096, "precomputed metric failed")

# candidate selection from a competitive receipt
competitive = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
  "measurements" => {
    "tokenize" => {
      "json" => {
        "large" => {
          "semalume_rust_cli" => { "samples_ms" => [100.0], "tokens" => 1000 },
          "semalume_rs_compiled" => { "samples_ms" => [10.0], "tokens" => 1000 },
          "semalume_rs_in_process" => { "samples_ms" => [20.0], "tokens" => 1000 },
          "pygments" => { "samples_ms" => [5.0], "tokens" => 800 },
        },
      },
    },
  },
}
candidates = CheckPerfBudget.candidates_for(competitive)
primary = candidates.find { |candidate| candidate[:engine] == "semalume_rs_compiled" }
cli_candidate = candidates.find { |candidate| candidate[:engine] == "semalume_rust_cli" }
assert(primary && primary[:budget_section] == "default", "competitive primary candidate missing")
assert(cli_candidate && cli_candidate[:budget_section] == "cli", "competitive CLI candidate missing")

legacy_competitive = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
  "measurements" => {
    "tokenize" => {
      "json" => {
        "large" => {
          "semalume_rust_cli" => { "samples_ms" => [100.0], "tokens" => 1000 },
        },
      },
    },
  },
}
legacy_candidates = CheckPerfBudget.candidates_for(legacy_competitive)
assert(legacy_candidates.length == 1 && legacy_candidates.first[:fallback_to_default],
       "legacy competitive receipt should fall back to CLI only")

warm = {
  "kind" => "semalume.warm-benchmark-receipt",
  "languages" => {
    "json" => { "input" => { "bytes" => 51_206 }, "rust" => { "samples_ms" => [400.0], "tokens" => 35_113 } },
  },
}
warm_candidates = CheckPerfBudget.candidates_for(warm)
assert(warm_candidates.length == 1 && warm_candidates.first[:language] == "json", "warm candidate failed")

single = { "language" => "json", "samples_ms" => [10.0], "tokens" => 5, "input_bytes" => 100 }
single_candidates = CheckPerfBudget.candidates_for(single)
assert(single_candidates.length == 1 && single_candidates.first[:engine] == "tokenize_bench",
       "single tokenize_bench candidate failed")

# evaluate: each SLO dimension fails independently
candidate = {
  label: "json/large/engine", bytes: 10_000,
  record: { "samples_ms" => [1000.0], "tokens" => 1000, "peak_rss_bytes" => 2048 }
}
budget = {
  "max_median_ms" => 500,
  "max_p95_ms" => 500,
  "max_p99_ms" => 500,
  "min_mb_per_second" => 1.0,
  "min_tokens_per_second" => 5_000,
  "max_peak_rss_bytes" => 1024,
}
failures, _notes, _metrics = CheckPerfBudget.evaluate(candidate, budget)
assert(failures.any? { |failure| failure.include?("median") }, "median budget failure missing")
assert(failures.any? { |failure| failure.include?("p95") }, "p95 budget failure missing")
assert(failures.any? { |failure| failure.include?("p99") }, "p99 budget failure missing")
assert(failures.any? { |failure| failure.include?("throughput") }, "throughput budget failure missing")
assert(failures.any? { |failure| failure.include?("tokens/s") }, "tokens/s budget failure missing")
assert(failures.any? { |failure| failure.include?("peak RSS") }, "memory budget failure missing")

# missing metric: skip unless strict
missing_candidate = {
  label: "json/large/engine", bytes: 10_000,
  record: { "samples_ms" => [10.0], "tokens" => 1000 }
}
missing_budget = { "max_median_ms" => 1000, "max_peak_rss_bytes" => 1024 }
lenient_failures, lenient_notes, _ = CheckPerfBudget.evaluate(missing_candidate, missing_budget, strict_metrics: false)
assert(lenient_failures.empty?, "missing memory should be skipped when not strict")
assert(lenient_notes.any? { |note| note.include?("peak RSS") }, "missing memory note absent")
strict_failures, _notes, _ = CheckPerfBudget.evaluate(missing_candidate, missing_budget, strict_metrics: true)
assert(strict_failures.any? { |failure| failure.include?("peak RSS") }, "strict missing memory should fail")

# wasm linear memory budget
wasm_candidate = {
  label: "json/large/engine", bytes: 10_000,
  record: { "samples_ms" => [10.0], "tokens" => 1000, "peak_rss_bytes" => 2048,
            "wasm_linear_memory_bytes" => 4_194_304 }
}
wasm_budget = { "max_median_ms" => 1000, "max_peak_rss_bytes" => 1_048_576,
                "max_wasm_linear_memory_bytes" => 2_097_152 }
wasm_failures, _notes, _ = CheckPerfBudget.evaluate(wasm_candidate, wasm_budget)
assert(wasm_failures.any? { |failure| failure.include?("wasm linear memory") },
       "wasm linear memory budget failure missing")

# quiet-host verdict enforcement
quiet_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "machine" => {
    "quiet_host" => true, "quiet_threshold" => 4.0,
    "load_average_samples" => [{ "phase" => "start", "load_average" => [0.5, 0.4, 0.3] }],
    "load_average_start" => [0.5, 0.4, 0.3], "load_average_end" => [0.6, 0.5, 0.4],
  },
}
assert(CheckPerfBudget.quiet_failures(quiet_receipt).empty?, "quiet receipt should pass quiet check")
assert(CheckPerfBudget.quiet_failures({ "kind" => "semalume.competitive-benchmark-receipt" }).any?,
       "missing quiet verdict should fail")
assert(CheckPerfBudget.quiet_failures({ "kind" => "semalume.competitive-benchmark-receipt",
                                        "machine" => { "quiet_host" => true, "quiet_threshold" => 4.0,
                                                       "load_average_samples" => [] } }).any?,
       "receipt without load samples should fail quiet check")
contended_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "machine" => {
    "quiet_host" => false, "quiet_threshold" => 4.0,
    "load_average_samples" => [{ "phase" => "start", "load_average" => [12.0, 10.0, 9.0] }],
    "load_average_start" => [12.0, 10.0, 9.0], "load_average_end" => [11.0, 10.0, 9.0],
  },
}
assert(CheckPerfBudget.quiet_failures(contended_receipt).any? { |f| f.include?("contended") },
       "contended receipt should fail quiet check")
assert(CheckPerfBudget.quiet_failures(contended_receipt, require_quiet: false).empty?,
       "contended receipt should pass when quiet check disabled")
inconsistent_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "machine" => {
    "quiet_host" => true, "quiet_threshold" => 4.0,
    "load_average_samples" => [{ "phase" => "start", "load_average" => [9.0, 8.0, 7.0] }],
  },
}
assert(CheckPerfBudget.quiet_failures(inconsistent_receipt).any? { |f| f.include?("exceeds quiet_threshold") },
       "quiet_host=true with a high load sample should fail")
generic_receipt = { "kind" => "semalume.warm-benchmark-receipt", "machine" => { "quiet_host" => false } }
assert(CheckPerfBudget.quiet_failures(generic_receipt).empty?,
       "non-competitive receipts should not be quiet-gated")

# deterministic aggregation verification
aggregated_record = CompetitiveBenchmark.enrich(
  { "samples_ms" => [10.0, 20.0, 30.0, 40.0, 50.0], "tokens" => 1000, "peak_rss_bytes" => 4096 },
  bytes: 10_000
)
aggregated_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
  "measurements" => {
    "tokenize" => { "json" => { "large" => { "semalume_rs_compiled" => aggregated_record } } },
  },
}
assert(CheckPerfBudget.verify_aggregation_failures(aggregated_receipt).empty?,
       "harness-produced aggregates should verify")
tampered = JSON.parse(JSON.generate(aggregated_record))
tampered["median_ms"] = 25.0
tampered_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
  "measurements" => { "tokenize" => { "json" => { "large" => { "semalume_rs_compiled" => tampered } } } },
}
assert(CheckPerfBudget.verify_aggregation_failures(tampered_receipt).any? { |f| f.include?("aggregation mismatch") },
       "tampered median should fail aggregation verification")

# streaming candidate selection and budgets
streaming_record = {
  "engine" => "semalume-rs-streaming", "engine_id" => "semalume_rs_stateful_append",
  "kind" => "streaming_tokenizer", "strategy" => "stateful_append",
  "chunk_bytes" => 512, "chunks" => 16, "rounds" => 3, "input_bytes" => 8192, "tokens" => 1000,
  "chunk_samples_ms" => [1.0, 1.1, 1.2], "median_ms" => 1.1, "p50_ms" => 1.1, "p95_ms" => 1.19,
  "p99_ms" => 1.198, "min_ms" => 1.0, "max_ms" => 1.2, "mean_ms" => 1.1, "stdev_ms" => 0.0816,
  "total_ms" => 16.0, "round_total_ms" => [16.0, 16.0, 16.0], "ttft_ms" => 1.0,
  "ttft_samples_ms" => [1.0, 1.0, 1.0], "mb_per_second" => 0.512,
  "tokens_per_second" => 62_500.0, "peak_rss_bytes" => 4096,
  "iterations" => 3, "aggregation" => { "sample_count" => 3 },
}
streaming_receipt = {
  "kind" => "semalume.competitive-benchmark-receipt",
  "inputs" => { "json" => { "large" => { "bytes" => 10_000 }, "stream" => { "bytes" => 8192 } } },
  "measurements" => {
    "tokenize" => {
      "json" => {
        "large" => {
          "semalume_rs_compiled" => { "samples_ms" => [10.0], "tokens" => 1000, "peak_rss_bytes" => 4096 },
        },
      },
    },
    "streaming" => { "json" => { "semalume_rs_stateful_append" => streaming_record } },
  },
}
streaming_candidates = CheckPerfBudget.candidates_for(streaming_receipt, all_input_kinds: true)
streaming_candidate = streaming_candidates.find { |candidate| candidate[:streaming] }
assert(streaming_candidate && streaming_candidate[:input_kind] == "streaming",
       "streaming candidate missing under --all-input-kinds")
assert(CheckPerfBudget.candidates_for(streaming_receipt).none? { |candidate| candidate[:streaming] },
       "streaming candidates should not be selected for the default large-only check")
streaming_budget = { "max_ttft_ms" => 10.0, "max_total_ms" => 100.0, "min_mb_per_second" => 0.01,
                     "min_tokens_per_second" => 10, "max_peak_rss_bytes" => 1_048_576 }
streaming_failures, _streaming_notes, streaming_metrics = CheckPerfBudget.evaluate_streaming(
  streaming_candidate, streaming_budget
)
assert(streaming_failures.empty?, "streaming record should fit generous budget: #{streaming_failures.inspect}")
assert(streaming_metrics["ttft_ms"] == 1.0 && streaming_metrics["total_ms"] == 16.0,
       "streaming metrics derivation failed")
tight_streaming_budget = streaming_budget.merge("max_ttft_ms" => 0.5, "max_total_ms" => 5.0)
tight_failures, _notes, _ = CheckPerfBudget.evaluate_streaming(streaming_candidate, tight_streaming_budget)
assert(tight_failures.any? { |f| f.include?("ttft") }, "ttft budget failure missing")
assert(tight_failures.any? { |f| f.include?("total") }, "streaming total budget failure missing")
assert(CheckPerfBudget.verify_aggregation_failures(streaming_receipt).empty?,
       "streaming record aggregation should verify")
kind_budget_language = {
  "max_median_ms" => 5000,
  "input_kinds" => {
    "large" => { "max_median_ms" => 1000 },
    "corpus" => { "max_median_ms" => 700 },
    "streaming" => streaming_budget,
  },
}
large_candidate = { input_kind: "large", budget_section: "default", fallback_to_default: false }
corpus_candidate = { input_kind: "corpus", budget_section: "default", fallback_to_default: false }
assert(CheckPerfBudget.budget_for(large_candidate, kind_budget_language)["max_median_ms"] == 1000,
       "input_kinds large budget selection failed")
assert(CheckPerfBudget.budget_for(corpus_candidate, kind_budget_language)["max_median_ms"] == 700,
       "input_kinds corpus budget selection failed")
assert(CheckPerfBudget.budget_for(streaming_candidate, kind_budget_language)["max_ttft_ms"] == 10.0,
       "input_kinds streaming budget selection failed")
unknown_candidate = { input_kind: "other", budget_section: "default", fallback_to_default: false }
assert(CheckPerfBudget.budget_for(unknown_candidate, kind_budget_language)["max_median_ms"] == 5000,
       "unknown input kind should fall back to language defaults")

# end-to-end gate with temp receipts
Dir.mktmpdir do |dir|
  quiet_machine = {
    "quiet_host" => true, "quiet_threshold" => 4.0,
    "load_average_samples" => [{ "phase" => "start", "load_average" => [0.2, 0.2, 0.2] }],
    "load_average_start" => [0.2, 0.2, 0.2], "load_average_end" => [0.3, 0.3, 0.3],
  }
  contended_machine = {
    "quiet_host" => false, "quiet_threshold" => 4.0,
    "load_average_samples" => [{ "phase" => "start", "load_average" => [9.0, 8.0, 7.0] }],
    "load_average_start" => [9.0, 8.0, 7.0], "load_average_end" => [8.0, 8.0, 7.0],
  }
  pass_tokenize = {
    "tokenize" => {
      "json" => {
        "large" => {
          "semalume_rs_compiled" => {
            "samples_ms" => [10.0], "tokens" => 1000, "peak_rss_bytes" => 4096
          },
          "semalume_rust_cli" => {
            "samples_ms" => [30.0], "tokens" => 1000, "peak_rss_bytes" => 8192
          },
        },
      },
    },
  }
  receipts = {
    "pass.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
      "machine" => quiet_machine,
      "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
      "measurements" => pass_tokenize,
    },
    "fail.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
      "machine" => quiet_machine,
      "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
      "measurements" => {
        "tokenize" => {
          "json" => {
            "large" => {
              "semalume_rs_compiled" => {
                "samples_ms" => [5000.0], "tokens" => 1000, "peak_rss_bytes" => 4096
              },
            },
          },
        },
      },
    },
    "unbudgeted.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
      "machine" => quiet_machine,
      "inputs" => { "other" => { "large" => { "bytes" => 10_000 } } },
      "measurements" => {
        "tokenize" => {
          "other" => {
            "large" => {
              "semalume_rs_compiled" => {
                "samples_ms" => [10.0], "tokens" => 1000, "peak_rss_bytes" => 4096
              },
            },
          },
        },
      },
    },
    "contended.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
      "machine" => contended_machine,
      "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
      "measurements" => pass_tokenize,
    },
    "streaming.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
      "machine" => quiet_machine,
      "inputs" => { "json" => { "large" => { "bytes" => 10_000 }, "stream" => { "bytes" => 8192 } } },
      "measurements" => pass_tokenize.merge(
        "streaming" => { "json" => { "semalume_rs_stateful_append" => streaming_record } }
      ),
    },
  }
  budgets = {
    "kind" => "semalume.perf-budgets",
    "schema_version" => "1.2.0",
    "description" => "test budgets",
    "input_kind" => "large",
    "languages" => {
      "json" => {
        "max_median_ms" => 1000,
        "max_p95_ms" => 1500,
        "min_mb_per_second" => 0.1,
        "min_tokens_per_second" => 100,
        "max_peak_rss_bytes" => 1_048_576,
        "cli" => {
          "max_median_ms" => 2000,
          "max_p95_ms" => 2500,
          "min_mb_per_second" => 0.05,
          "min_tokens_per_second" => 100,
          "max_peak_rss_bytes" => 1_048_576
        },
        "input_kinds" => {
          "large" => {
            "max_median_ms" => 1000, "max_p95_ms" => 1500,
            "min_mb_per_second" => 0.1, "min_tokens_per_second" => 100,
            "max_peak_rss_bytes" => 1_048_576,
            "cli" => {
              "max_median_ms" => 2000, "max_p95_ms" => 2500,
              "min_mb_per_second" => 0.05, "min_tokens_per_second" => 100,
              "max_peak_rss_bytes" => 1_048_576
            }
          },
          "streaming" => {
            "max_ttft_ms" => 10.0, "max_total_ms" => 100.0,
            "min_mb_per_second" => 0.01, "min_tokens_per_second" => 10,
            "max_peak_rss_bytes" => 1_048_576
          }
        }
      }
    }
  }
  receipts.each { |name, data| File.write(File.join(dir, name), JSON.pretty_generate(data)) }
  budget_path = File.join(dir, "budgets.json")
  File.write(budget_path, JSON.pretty_generate(budgets))

  passing_output, passing_errors = capture_output do
    CheckPerfBudget.run(receipt: File.join(dir, "pass.json"), budgets: budget_path,
                        input_kind: nil, strict_metrics: true)
  end
  assert(passing_output.include?("Performance budget: 2 measurement(s) within budget"),
         "passing competitive receipt did not report success")
  assert(passing_errors.empty?, "passing receipt wrote errors: #{passing_errors}")

  failing_status = nil
  failing_output, failing_errors = capture_output do
    failing_status = CheckPerfBudget.run(receipt: File.join(dir, "fail.json"), budgets: budget_path,
                                         input_kind: nil, strict_metrics: true)
  end
  assert(failing_status == 1, "failing competitive receipt passed")
  assert(!failing_errors.empty? && failing_errors.include?("exceeds budget"),
         "failing competitive receipt did not report a budget failure")
  unbudgeted_status = nil
  capture_output do
    unbudgeted_status = CheckPerfBudget.run(receipt: File.join(dir, "unbudgeted.json"),
                                            budgets: budget_path, input_kind: nil, strict_metrics: true)
  end
  assert(unbudgeted_status == 1, "unbudgeted language should fail")

  contended_status = nil
  _pending_out, contended_errors = capture_output do
    contended_status = CheckPerfBudget.run(receipt: File.join(dir, "contended.json"),
                                           budgets: budget_path, input_kind: nil, strict_metrics: true)
  end
  assert(contended_status == 1, "contended receipt should fail the budget gate")
  assert(contended_errors.include?("contended host"), "contended receipt should explain contamination")
  contended_allowed = nil
  _pending_out, allowed_errors = capture_output do
    contended_allowed = CheckPerfBudget.run(receipt: File.join(dir, "contended.json"),
                                            budgets: budget_path, input_kind: nil, strict_metrics: true,
                                            require_quiet: false)
  end
  assert(contended_allowed.zero?, "contended receipt should pass when quiet enforcement is disabled: #{allowed_errors}")

  streaming_status = nil
  streaming_output, streaming_errors = capture_output do
    streaming_status = CheckPerfBudget.run(receipt: File.join(dir, "streaming.json"),
                                           budgets: budget_path, input_kind: nil, strict_metrics: true,
                                           all_input_kinds: true, verify_aggregation: true)
  end
  assert(streaming_status.zero?, "streaming receipt should pass with all kinds: #{streaming_errors}")
  assert(streaming_output.include?("Performance budget: 3 measurement(s) within budget"),
         "all-input-kinds run should check tokenize, CLI and streaming: #{streaming_output}")
  assert(streaming_output.include?("json/streaming/semalume_rs_stateful_append"),
         "streaming candidate should be reported")

  warm_receipt = {
    "kind" => "semalume.warm-benchmark-receipt",
    "languages" => {
      "json" => {
        "input" => { "bytes" => 10_000 },
        "rust" => { "samples_ms" => [10.0, 20.0, 30.0], "tokens" => 1000 }
      }
    }
  }
  warm_path = File.join(dir, "warm.json")
  File.write(warm_path, JSON.pretty_generate(warm_receipt))
  warm_output, warm_errors = capture_output do
    CheckPerfBudget.run(receipt: warm_path, budgets: budget_path, input_kind: nil,
                        strict_metrics: false)
  end
  assert(warm_output.include?("Performance budget: 1 measurement(s) within budget"),
         "warm receipt should pass without strict memory")
  assert(warm_errors.empty?, "non-strict warm receipt wrote errors: #{warm_errors}")
  strict_status = nil
  capture_output do
    strict_status = CheckPerfBudget.run(receipt: warm_path, budgets: budget_path, input_kind: nil,
                                        strict_metrics: true)
  end
  assert(strict_status == 1, "warm receipt missing memory should fail strict gate")
end

puts "check perf budget helpers ok"
