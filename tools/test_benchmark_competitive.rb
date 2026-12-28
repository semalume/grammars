#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative "benchmark_competitive"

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
assert(CompetitiveBenchmark::TREE_SITTER_LANGUAGES.include?("javascript"), "javascript Tree-sitter baseline missing")
assert(CompetitiveBenchmark::TREE_SITTER_LANGUAGES.include?("markdown"), "markdown Tree-sitter baseline missing")
assert(!CompetitiveBenchmark::TREE_SITTER_LANGUAGES.include?("adoc"), "adoc should be an explicit Tree-sitter skip")

puts "benchmark competitive helpers ok"
