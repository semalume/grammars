#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline self-test for tools/tailor_lite_grammar.rb (the projection-equivalence
# gate): token-stream comparison, parse-failure partition, mixed-role reporting
# and derived-file drift detection on synthetic fixtures.
#
#   ruby tools/test_tailor_lite_grammar.rb

require "json"
require "tmpdir"

require_relative "tailor_lite_grammar"

module TestTailorLiteGrammar
  class AssertionFailed < StandardError; end

  module_function

  def assert(condition, message = "assertion failed")
    raise AssertionFailed, message unless condition
  end

  def assert_equal(expected, actual, message = nil)
    return if expected == actual

    raise AssertionFailed, "#{message || 'not equal'}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def test_stream_tokens
    payload = { "tokens" => [
      { "offset" => 0, "length" => 8, "role" => "keyword.declaration" },
      { "offset" => 8, "length" => 1, "role" => "whitespace" }
    ] }
    assert_equal([[0, 8, "keyword.declaration"], [8, 1, "whitespace"]],
                 TailorLiteGrammar.stream_tokens(payload))
    assert_equal([], TailorLiteGrammar.stream_tokens({}))
  end

  def test_corpus_tokens_and_compare
    corpus_case = { "tokens" => [
      { "offset" => 0, "length" => 5, "role" => "comment.line" }
    ] }
    expected = TailorLiteGrammar.corpus_tokens(corpus_case)
    assert_equal([[0, 5, "comment.line"]], expected)
    assert_equal([], TailorLiteGrammar.compare_streams(expected, expected))

    diff = TailorLiteGrammar.compare_streams(expected, [[0, 5, "text"]])
    assert_equal(1, diff.length)
    assert(diff.first.include?("token 0"), "difference names the token index")

    count_diff = TailorLiteGrammar.compare_streams(expected, [])
    assert(count_diff.any? { |line| line.include?("token count") }, "reports count mismatch")
  end

  def test_unexpected_parse_failures
    corpus = { "cases" => [
      { "name" => "good", "tags" => ["valid"] },
      { "name" => "broken_string", "tags" => ["recovery"] }
    ] }
    ok_report = { "parse_failures" => ["broken_string: Parse failed at offset 1"] }
    assert_equal([], TailorLiteGrammar.unexpected_parse_failures(ok_report, corpus))

    bad_report = { "parse_failures" => [
      "good: Parse failed at offset 0",
      "broken_string: Parse failed at offset 1"
    ] }
    unexpected = TailorLiteGrammar.unexpected_parse_failures(bad_report, corpus)
    assert_equal(1, unexpected.length)
    assert(unexpected.first.start_with?("good:"), "flags non-recovery parse failures")
  end

  def test_mixed_role_captures
    assert_equal({}, TailorLiteGrammar.mixed_role_captures({ "mixed_role_captures" => {} }))
    assert_equal({}, TailorLiteGrammar.mixed_role_captures({}))
    mixed = { "name" => { "roles" => { "text" => 2.0 } } }
    assert_equal(mixed, TailorLiteGrammar.mixed_role_captures({ "mixed_role_captures" => mixed }))
  end

  def test_sync_derived_files
    Dir.mktmpdir("tailor-gate-test") do |root|
      derived = File.join(root, "derived")
      language = File.join(root, "language")
      Dir.mkdir(derived)
      Dir.mkdir(language)
      File.write(File.join(derived, "demo.parg"), "grammar Demo {}\n")
      File.write(File.join(derived, "demo.smls"), "semalume_semantics \"1.0\" language demo {}\n")
      File.write(File.join(language, "demo.parg"), "grammar Demo {}\n")
      File.write(File.join(language, "demo.smls"), "stale\n")

      drift = TailorLiteGrammar.sync_derived_files(derived_dir: derived, language_dir: language,
                                                   language: "demo", write: false)
      assert_equal(["demo.smls drifted from the deep grammar derivation"], drift)

      TailorLiteGrammar.sync_derived_files(derived_dir: derived, language_dir: language,
                                           language: "demo", write: true)
      assert_equal(File.binread(File.join(derived, "demo.smls")),
                   File.binread(File.join(language, "demo.smls")))

      missing = TailorLiteGrammar.sync_derived_files(derived_dir: derived, language_dir: root,
                                                     language: "absent", write: false)
      assert(missing.any? { |line| line.include?("missing committed") }, "reports missing files")
    end
  end

  def run
    tests = %w[test_stream_tokens test_corpus_tokens_and_compare
               test_unexpected_parse_failures test_mixed_role_captures
               test_sync_derived_files]
    failures = 0
    tests.each do |name|
      send(name)
      puts "ok - #{name}"
    rescue AssertionFailed => e
      failures += 1
      warn "FAIL - #{name}: #{e.message}"
    end
    raise "test_tailor_lite_grammar: #{failures} failure(s)" if failures.positive?

    puts "all tailor lite grammar tests passed"
  end
end

TestTailorLiteGrammar.run if $PROGRAM_NAME == __FILE__
