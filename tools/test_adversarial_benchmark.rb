#!/usr/bin/env ruby
# frozen_string_literal: true
require_relative "adversarial_benchmark"
cases = AdversarialBenchmark.cases
abort "no adversarial cases found" if cases.empty?
failures = AdversarialBenchmark.verify(cases)
abort failures.first(5).join("\n") unless failures.empty?
bad = [{ "language" => "x", "name" => "bad", "tags" => ["edge"], "input" => "abc",
         "tokens" => [{ "offset" => 1, "length" => 2, "role" => "text" }] }]
abort "bad stream should fail" if AdversarialBenchmark.verify(bad).empty?
receipt = AdversarialBenchmark.receipt(cases)
abort "receipt count mismatch" unless receipt["case_count"] == cases.length
puts "adversarial benchmark tests: all passed (#{cases.length} cases)"
