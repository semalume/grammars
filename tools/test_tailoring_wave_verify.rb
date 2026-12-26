#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline self-test for tools/tailoring_wave_verify.rb: blocker
# classification, selector/embed bookkeeping, candidate verification (resolved
# and blocked paths with an injected tailor runner), receipt ordering/counts
# and the gated provenance-free digest used by --check.
#
#   ruby tools/test_tailoring_wave_verify.rb

require "fileutils"
require "json"
require "tmpdir"

require_relative "tailoring_wave_verify"

module TestTailoringWaveVerify
  class AssertionFailed < StandardError; end

  module_function

  def assert(condition, message = "assertion failed")
    raise AssertionFailed, message unless condition
  end

  def assert_equal(expected, actual, message = nil)
    return if expected == actual

    raise AssertionFailed, "#{message || 'not equal'}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def test_classify_tailor_error
    selector = TailoringWaveVerify.classify_tailor_error(
      "error: rule selector \"apl_ws\" names capture \"apl_ws\", which the deep grammar does not expose"
    )
    assert_equal({ "code" => "selector-unresolved", "kind" => "rule", "selector" => "apl_ws",
                   "capture" => "apl_ws" }, selector)

    path_selector = TailoringWaveVerify.classify_tailor_error(
      "error: path selector \"container.selected\" names capture \"selected\", which the deep grammar does not expose"
    )
    assert_equal("path", path_selector["kind"])
    assert_equal("container.selected", path_selector["selector"])
    assert_equal("selected", path_selector["capture"])

    stateful = TailoringWaveVerify.classify_tailor_error(
      "error: deep grammar declares state slots; extraction preserves stateless grammars only"
    )
    assert_equal({ "code" => "stateful-deep-grammar" }, stateful)

    no_selectors = TailoringWaveVerify.classify_tailor_error(
      "error: no rule, path or embed selectors found in .smls source"
    )
    assert_equal({ "code" => "bindings-no-selectors" }, no_selectors)

    malformed = TailoringWaveVerify.classify_tailor_error(
      "error: line 4: rule selector \"a.b\" must be a single capture name"
    )
    assert_equal({ "code" => "bindings-malformed" }, malformed)

    compile = TailoringWaveVerify.classify_tailor_error(
      "error: extracted grammar does not compile: bad reference"
    )
    assert_equal({ "code" => "projection-does-not-compile" }, compile)

    unknown = TailoringWaveVerify.classify_tailor_error("error: something new\nsecond line")
    assert_equal("tailor-failed", unknown["code"])
    assert_equal("error: something new", unknown["detail"])
  end

  def test_selector_and_embed_declarations
    source = <<~SMLS
      semalume_semantics "1.0" language demo {
        # rule ignored_comment -> scope text
        rule spacing_tok -> scope text
        rule comment_line_tok -> scope comment.line
        path body.inner -> scope string
          embed script_body with grammar "../javascript/javascript.parg" entry "main"
        embed style_body with grammar "../css/css.parg" entry "main"
      }
    SMLS
    selectors = TailoringWaveVerify.selector_declarations(source)
    assert_equal(5, selectors.length, "counts rule/path/embed declarations, ignores comments")
    assert_equal(["rule", "spacing_tok"], selectors[0].values_at("kind", "selector"))
    assert_equal("path", selectors[2]["kind"])
    assert_equal("embed", selectors[3]["kind"])
    assert_equal("script_body", selectors[3]["selector"])
    assert_equal("style_body", selectors[4]["selector"])

    embeds = TailorLiteGrammar.embed_declarations(source)
    assert_equal(2, embeds.length)
    assert_equal(["script_body", "javascript"], embeds[0].values_at(:capture, :language))
  end

  def test_missing_embeds
    Dir.mktmpdir("wave-verify-embeds") do |root|
      Dir.mkdir(File.join(root, "languages"))
      FileUtils.mkdir_p(File.join(root, "languages", "present"))
      File.write(File.join(root, "languages", "present", "present.smls"), "")
      source = <<~SMLS
        embed ok_body with grammar "../present/present.parg" entry "main"
        embed missing_body with grammar "../absent/absent.parg" entry "main"
      SMLS
      missing = TailoringWaveVerify.missing_embeds(root, source)
      assert_equal([{ "capture" => "missing_body", "language" => "absent" }], missing)
    end
  end

  def fixture_root(dir, language: "demo", smls: "rule token -> scope text\n", deep: "grammar Demo {}\n")
    FileUtils.mkdir_p(File.join(dir, "languages", language))
    File.write(File.join(dir, "languages", language, "#{language}.smls"), smls)
    parsanol = File.join(dir, "parsanol")
    FileUtils.mkdir_p(File.join(parsanol, "grammars"))
    File.write(File.join(parsanol, "grammars", "#{language}.parg"), deep)
    [dir, parsanol]
  end

  def candidate(language: "demo", path: "grammars/demo.parg")
    {
      "language" => language, "unit" => language, "path" => path, "tier" => "A",
      "parser_rules" => 10, "fidelity_gap_cause" => "ordered-choice-partial",
      "fidelity_gap" => "oracle-only 1", "oracle_available" => true
    }
  end

  def test_verify_candidate_resolved
    Dir.mktmpdir("wave-verify-ok") do |dir|
      root, parsanol = fixture_root(dir)
      sha = TailoringWaveVerify.sha256_file(File.join(parsanol, "grammars", "demo.parg"))
      mapping = { "languages" => { "demo" => { "deep" => { "sha256" => sha } } } }
      report = {
        "deep_grammar" => { "sha256" => sha },
        "bindings" => { "sha256" => "sha256:bindings", "selectors" => [{ "kind" => "rule", "selector" => "token" }] },
        "selected_captures" => ["token"], "kept_captures" => ["token"],
        "grammar" => { "sha256" => "sha256:derived" }
      }
      runner = ->(**_args) { { "ok" => true, "report" => report, "tool_version" => "0.1.20" } }

      result = TailoringWaveVerify.verify_candidate(
        candidate, root: root, parsanol: parsanol, mapping: mapping, runner: runner
      )
      assert_equal("resolved", result["status"])
      assert_equal(nil, result["blocker"])
      assert_equal(1, result.dig("bindings", "selectors"))
      assert_equal(1, result.dig("projection", "selected_captures"))
      assert_equal("sha256:derived", result.dig("projection", "derived_grammar_sha256"))
      assert(result.dig("projection", "report_digest").to_s.start_with?("sha256:"), "records report digest")
    end
  end

  def test_verify_candidate_blocked
    Dir.mktmpdir("wave-verify-blocked") do |dir|
      root, parsanol = fixture_root(dir)
      sha = TailoringWaveVerify.sha256_file(File.join(parsanol, "grammars", "demo.parg"))
      mapping = { "languages" => { "demo" => { "deep" => { "sha256" => sha } } } }
      runner = ->(**_args) do
        { "ok" => false,
          "error" => "error: rule selector \"token\" names capture \"token\", which the deep grammar does not expose" }
      end

      result = TailoringWaveVerify.verify_candidate(
        candidate, root: root, parsanol: parsanol, mapping: mapping, runner: runner
      )
      assert_equal("blocked", result["status"])
      assert_equal("selector-unresolved", result.dig("blocker", "code"))
      assert_equal("token", result.dig("blocker", "selector"))
    end
  end

  def test_verify_candidate_embed_unresolved_and_missing_bindings
    Dir.mktmpdir("wave-verify-embed") do |dir|
      source = "rule token -> scope text\nembed body with grammar \"../absent/absent.parg\" entry \"main\"\n"
      root, parsanol = fixture_root(dir, smls: source)
      sha = TailoringWaveVerify.sha256_file(File.join(parsanol, "grammars", "demo.parg"))
      mapping = { "languages" => { "demo" => { "deep" => { "sha256" => sha } } } }
      report = {
        "deep_grammar" => { "sha256" => sha }, "bindings" => { "sha256" => "sha256:b", "selectors" => [] },
        "selected_captures" => [], "kept_captures" => [], "grammar" => { "sha256" => "sha256:d" }
      }
      runner = ->(**_args) { { "ok" => true, "report" => report, "tool_version" => "0.1.20" } }
      result = TailoringWaveVerify.verify_candidate(
        candidate, root: root, parsanol: parsanol, mapping: mapping, runner: runner
      )
      assert_equal("blocked", result["status"])
      assert_equal("embed-unresolved", result.dig("blocker", "code"))
      assert_equal([{ "capture" => "body", "language" => "absent" }], result.dig("blocker", "embeds"))

      File.write(File.join(parsanol, "grammars", "ghost.parg"), "grammar Ghost {}\n")
      missing = TailoringWaveVerify.verify_candidate(
        candidate(language: "ghost", path: "grammars/ghost.parg"),
        root: dir, parsanol: parsanol, mapping: { "languages" => {} }, runner: runner
      )
      assert_equal("blocked", missing["status"])
      assert_equal("bindings-missing", missing.dig("blocker", "code"))
      assert_equal("languages/ghost/ghost.smls", missing.dig("blocker", "path"))
    end
  end

  def test_receipt_counts_and_gated_digest
    candidates = [
      { "language" => "a", "status" => "blocked", "fidelity_gap_cause" => "ordered-choice",
        "blocker" => { "code" => "selector-unresolved" } },
      { "language" => "b", "status" => "resolved", "fidelity_gap_cause" => "none", "blocker" => nil },
      { "language" => "c", "status" => "blocked", "fidelity_gap_cause" => "ordered-choice",
        "blocker" => { "code" => "stateful-deep-grammar" } }
    ]
    counts = TailoringWaveVerify.summarize(candidates)
    assert_equal(3, counts["candidates"])
    assert_equal(1, counts["resolved"])
    assert_equal(2, counts["blocked"])
    assert_equal({ "blocked" => 2, "resolved" => 1 }, counts["by_status"])
    assert_equal({ "selector-unresolved" => 1, "stateful-deep-grammar" => 1 }, counts["by_blocker"])
    assert_equal({ "none" => 1, "ordered-choice" => 2 }, counts["by_scheduled_cause"])

    wave = { "source" => { "ledger_units" => 3 }, "policy" => { "gate" => "tools/tailor_lite_grammar.rb --check" } }
    mapping = { "source" => { "repository" => "parsanol/grammars", "commit" => "abc" } }
    receipt = TailoringWaveVerify.build_receipt(
      wave: wave, wave_sha256: "sha256:wave", mapping: mapping, candidates: candidates,
      tool_version: "0.1.20"
    )
    assert_equal("semalume.tailoring-wave-verification", receipt["kind"])
    assert_equal(%w[a b c], receipt["candidates"].map { |entry| entry["language"] })

    replayed = TailoringWaveVerify.build_receipt(
      wave: wave, wave_sha256: "sha256:wave", mapping: mapping, candidates: candidates,
      tool_version: "9.9.9"
    )
    assert_equal(TailoringWaveVerify.gated_digest(receipt), TailoringWaveVerify.gated_digest(replayed),
                 "engine version is provenance-only and must not churn the gate")

    drifted = Marshal.load(Marshal.dump(replayed))
    drifted["candidates"][0]["status"] = "resolved"
    assert(TailoringWaveVerify.gated_digest(receipt) != TailoringWaveVerify.gated_digest(drifted),
           "candidate status changes the gated digest")
  end

  def test_verify_candidate_rejects_deep_sha_drift
    Dir.mktmpdir("wave-verify-sha") do |dir|
      root, parsanol = fixture_root(dir)
      mapping = { "languages" => { "demo" => { "deep" => { "sha256" => "sha256:stale" } } } }
      runner = ->(**_args) { raise "runner must not be called on a deep-grammar pin mismatch" }
      raised = false
      begin
        TailoringWaveVerify.verify_candidate(
          candidate, root: root, parsanol: parsanol, mapping: mapping, runner: runner
        )
      rescue RuntimeError => e
        raised = e.message.include?("deep grammar sha256 mismatch")
      end
      assert(raised, "raises on a deep-grammar sha256 mismatch")
    end
  end

  def run
    tests = %w[
      test_classify_tailor_error
      test_selector_and_embed_declarations
      test_missing_embeds
      test_verify_candidate_resolved
      test_verify_candidate_blocked
      test_verify_candidate_embed_unresolved_and_missing_bindings
      test_receipt_counts_and_gated_digest
      test_verify_candidate_rejects_deep_sha_drift
    ]
    failures = 0
    tests.each do |name|
      send(name)
      puts "ok - #{name}"
    rescue AssertionFailed => e
      failures += 1
      warn "FAIL - #{name}: #{e.message}"
    end
    raise "test_tailoring_wave_verify: #{failures} failure(s)" if failures.positive?

    puts "all tailoring wave verification tests passed"
  end
end

TestTailoringWaveVerify.run if $PROGRAM_NAME == __FILE__
