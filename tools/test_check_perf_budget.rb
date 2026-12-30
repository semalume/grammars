#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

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

# end-to-end gate with temp receipts
Dir.mktmpdir do |dir|
  receipts = {
    "pass.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
      "inputs" => { "json" => { "large" => { "bytes" => 10_000 } } },
      "measurements" => {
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
      },
    },
    "fail.json" => {
      "kind" => "semalume.competitive-benchmark-receipt",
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
  }
  budgets = {
    "kind" => "semalume.perf-budgets",
    "schema_version" => "1.1.0",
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
