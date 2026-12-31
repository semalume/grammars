#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-test for tools/conformance_badges.rb on a synthetic registry fixture:
# derivation of the conformance-badge artifact from the capability matrix,
# badge endpoint files, counts/tier/evidence payloads, drift detection, and
# consumer verification (checksum, entry digests, counts, source digests and
# fresh re-derivation).

require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require_relative "conformance_badges"

module TestConformanceBadges
  class AssertionFailed < StandardError; end

  STUB_COUNT = 48

  module_function

  def assert(condition, message = "assertion failed")
    raise AssertionFailed, message unless condition
  end

  def assert_equal(expected, actual, message = nil)
    return if expected == actual

    raise AssertionFailed, "#{message || 'not equal'}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def sha256(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def write_text(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def write_json(path, data)
    write_text(path, JSON.pretty_generate(data) + "\n")
  end

  def smll_source(id)
    <<~SMLL
      semalume_semantic_lint "1.0" language #{id} {
        title "#{id} semantic-lint profile"
        description "Test profile for #{id}."

        rule check_dup {
          severity error
          title "Duplicate declaration"
          message "duplicate '{name}'"
          kind duplicate-declaration
          declarations {
            selector capture name
          }
        }

        catalogue {
          entry check_dup {
            status implemented
            severity error
            title "Duplicate declaration"
          }
        }
      }
    SMLL
  end

  def semantic_cases(id)
    {
      "kind" => "semalume.semantic-lint-cases",
      "schema_version" => "1.0.0",
      "language" => id,
      "profile" => "#{id}.smll",
      "cases" => [
        { "name" => "clean_case", "tags" => ["clean"], "input" => "x", "expect" => [] },
        {
          "name" => "error_case",
          "tags" => ["duplicate-declaration"],
          "input" => "x x",
          "expect" => [{ "code" => "check_dup", "severity" => "error" }]
        }
      ]
    }
  end

  def semantic_receipt_entry(id)
    names = [
      "compiled profile passes static validation",
      "fixture cases reference #{id} profile",
      "fixture cases include clean and error families",
      "compiled grammar and semantics present",
      "smp semanticLint capability advertised",
      "smp model graph reports semantic lint profile"
    ]
    semantic_cases(id)["cases"].each do |test_case|
      name = test_case["name"]
      names << "cli #{name} diagnostics"
      names << "lsp push #{name}"
      names << "lsp pull #{name}"
      names << "smp open #{name}"
      names << "smp/diagnostics #{name}"
    end
    results = names.map { |name| { "name" => name, "passed" => true } }
    {
      "language" => id,
      "profile" => "#{id}.smll",
      "checks" => results.length,
      "passed" => results.length,
      "failures" => [],
      "results" => results
    }
  end

  def manifest(id, profile:, artifacts:)
    grammar_hash = sha256("grammar #{id}")
    manifest = {
      "kind" => "semalume.language",
      "schema_version" => "1.0.0",
      "id" => id,
      "title" => id.capitalize,
      "version" => "1.0.0",
      "entries" => [{ "name" => "main", "grammar_entry" => "main" }],
      "artifacts" => artifacts,
      "vocabulary_version" => "1.0.0",
      "service_model" => {
        "capabilities" => {
          "highlighting" => { "status" => "available", "component" => "syntax+classification" },
          "semantic_tokens" => { "status" => "deferred" },
          "diagnostics" => { "status" => "available" },
          "recovery" => { "status" => "available" },
          "embedded_languages" => { "status" => "not-applicable" },
          "formatting" => { "status" => "deferred" }
        },
        "components" => [
          { "name" => "syntax", "version" => "1.0.0", "capabilities" => ["highlighting", "recovery", "diagnostics"] },
          { "name" => "classification", "version" => "1.0.0", "capabilities" => ["highlighting"] }
        ]
      },
      "provenance" => {
        "upstream" => "test", "upstream_version" => "1.0.0",
        "upstream_class" => "Test::Grammar", "license" => "MIT"
      },
      "license" => "MIT",
      "corpus" => "corpus/corpus.json",
      "grammar_source" => {
        "repository" => "parsanol/grammars",
        "branch" => "main",
        "commit" => "a" * 40,
        "profile" => profile,
        "path" => "#{profile == "parser" ? "grammars" : "lite/grammars"}/#{id}.parg",
        "sha256" => grammar_hash
      }
    }
    if profile == "parser"
      manifest["projection"] = {
        "tool" => "semalume-rs tailor",
        "tool_version" => "0.1.4",
        "deep_grammar_sha256" => grammar_hash,
        "bindings_sha256" => sha256("smls #{id}"),
        "derived_grammar_sha256" => sha256("derived #{id}"),
        "selector_count" => 1,
        "embed_count" => 0,
        "report_digest" => sha256("report #{id}")
      }
    end
    manifest
  end

  def build_fixture(root)
    stubs = (0...STUB_COUNT).map { |index| format("stub_%02d", index) }
    specs = stubs.map { |id| [id, "tokenizer", false] }
    specs << ["fmt", "tokenizer", false]
    specs << ["prs", "parser", false]
    specs << ["sem", "parser", true]

    specs.each do |id, profile, lint|
      lang_dir = File.join(root, "languages", id)
      artifacts = {
        "grammar" => { "path" => "#{id}.parg", "source_hash" => sha256("grammar #{id}") },
        "semantics" => { "path" => "#{id}.smls", "source_hash" => sha256("smls #{id}") }
      }
      write_text(File.join(lang_dir, "#{id}.smls"),
                 "semalume_semantics \"1.0\" language #{id} {\n  grammar \"#{id}.parg\" entry \"main\"\n  rule token -> scope entity.name\n}\n")
      write_text(File.join(lang_dir, "#{id}.parg"), "grammar #{id} version \"1.0.0\" edition 2 {\n}\n") if profile == "parser"
      write_json(File.join(lang_dir, "corpus", "corpus.json"),
                 { "kind" => "semalume.corpus", "schema_version" => "1.0.0", "language" => id, "cases" => [] })
      if lint
        text = smll_source(id)
        write_text(File.join(lang_dir, "#{id}.smll"), text)
        write_json(File.join(lang_dir, "corpus", "semantic-cases.json"), semantic_cases(id))
        artifacts["semantic_lint"] = { "path" => "#{id}.smll", "source_hash" => sha256(text) }
      end
      write_json(File.join(lang_dir, "manifest.json"), manifest(id, profile: profile, artifacts: artifacts))
    end

    write_text(File.join(root, "formatting", "fmt.smlf"),
               "semalume_formatting \"fmt\" {\n  option indent_width 2\n}\n")
    write_json(File.join(root, "receipts", "format-conformance.json"), {
      "kind" => "semalume.format-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_conformance.rb",
      "checks" => 3,
      "passed" => 3,
      "failures" => [],
      "results" => [
        { "name" => "fmt/document/clean: formatted", "passed" => true },
        { "name" => "fmt/document/clean: idempotent", "passed" => true },
        { "name" => "fmt/range/clean: formatted", "passed" => true }
      ]
    })
    entry = semantic_receipt_entry("sem")
    write_json(File.join(root, "receipts", "semantic-lint-conformance.json"), {
      "kind" => "semalume.semantic-lint-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/semantic_lint_conformance.rb",
      "profiles" => 1,
      "checks" => entry["checks"],
      "passed" => entry["checks"],
      "failures" => [],
      "languages" => [entry]
    })
    priority_ids = (stubs.first(48) + %w[fmt sem])
    write_json(File.join(root, "mapping", "priority-languages.json"), {
      "kind" => "semalume.priority-languages",
      "schema_version" => "1.0.0",
      "selection" => "synthetic fixture",
      "tier_target" => "semantic",
      "languages" => priority_ids.map { |id| { "id" => id, "group" => "test" } }
    })
    write_json(File.join(root, "mapping", "semantic-depth-blockers.json"), {
      "kind" => "semalume.semantic-depth-blockers",
      "schema_version" => "1.0.0",
      "blocker_catalogue" => {
        "fixture-parser-blocker" => {
          "capability" => "parser", "owner" => "test",
          "title" => "Parser blocker", "detail" => "Synthetic parser blocker."
        },
        "fixture-lint-blocker" => {
          "capability" => "semantic_lint", "owner" => "test",
          "title" => "Lint blocker", "detail" => "Synthetic semantic-lint blocker."
        },
        "fixture-overlay-blocker" => {
          "capability" => "semantic_overlay", "owner" => "test",
          "title" => "Overlay blocker", "detail" => "Synthetic overlay blocker."
        }
      },
      "defaults" => ["fixture-overlay-blocker"],
      "languages" => (priority_ids - ["sem"]).to_h do |id|
        [id, { "blockers" => %w[fixture-parser-blocker fixture-lint-blocker] }]
      end
    })

    changed, errors = CapabilityMatrix.write_manifests(root)
    raise "fixture sync failed: #{errors.join('; ')}" unless errors.empty?
    raise "fixture sync touched #{changed} manifests" unless changed == specs.length

    matrix, _entries, errors = CapabilityMatrix.validate(root)
    raise "fixture validation failed: #{errors.join('; ')}" unless errors.empty?

    write_json(File.join(root, "receipts", "language-capability-matrix.json"), matrix)
    root
  end

  def run_main(args)
    out = StringIO.new
    err = StringIO.new
    old_out = $stdout
    old_err = $stderr
    begin
      $stdout = out
      $stderr = err
      [ConformanceBadges.main(args), out.string, err.string]
    ensure
      $stdout = old_out
      $stderr = old_err
    end
  end

  def resign(artifact)
    artifact["languages"].each { |entry| entry["entry_digest"] = ConformanceBadges.entry_digest(entry) }
    Semalume::CanonicalJSON.with_checksum(artifact)
  end

  def run_checks(root)
    badges_dir = File.join(root, "badges")
    code, _out, err = run_main(["--root", root, "--write"])
    assert_equal 0, code, "--write exit: #{err}"
    assert(File.file?(File.join(badges_dir, "index.json")), "index.json written")
    assert(File.file?(File.join(badges_dir, "summary.json")), "summary.json written")
    assert(File.file?(File.join(badges_dir, "languages", "sem.json")), "per-language badge written")

    artifact = JSON.parse(File.read(File.join(badges_dir, "index.json")))
    assert_equal [], Semalume::DataSupport.schema_errors(artifact, ConformanceBadges.schema_path), "schema valid"
    assert_equal 51, artifact["counts"]["languages"], "language count"
    assert_equal({ "tokenizer" => 49, "parser" => 1, "lint" => 0, "semantic" => 1 }, artifact["counts"]["tiers"], "tier counts")
    assert_equal 1, artifact["counts"]["priority"]["target_met"], "priority target met"
    assert_equal "51 languages", artifact["summary_badge"]["message"], "summary badge message"
    assert_equal "brightgreen", artifact["summary_badge"]["color"], "summary badge color"

    by_id = artifact["languages"].to_h { |entry| [entry["id"], entry] }
    assert_equal "tokenizer", by_id["stub_00"]["tier"], "stub tier"
    assert_equal "blue", by_id["stub_00"]["shields"]["color"], "tokenizer badge color"
    assert_equal "green", by_id["prs"]["shields"]["color"], "parser badge color"
    assert_equal "brightgreen", by_id["sem"]["shields"]["color"], "semantic badge color"
    assert_equal "semantic", by_id["sem"]["shields"]["message"], "badge message is the tier"
    assert_equal "languages/sem.json", by_id["sem"]["badge"], "badge path"
    assert_equal "https://raw.githubusercontent.com/semalume/grammars/main/badges/languages/sem.json",
                 by_id["sem"]["badge_url"], "badge url"
    assert_equal 3, by_id["fmt"]["conformance"].dig("formatting", "checks"), "formatting evidence"
    assert_equal 16, by_id["sem"]["conformance"].dig("semantic_lint", "checks"), "semantic-lint checks"
    assert_equal 16, by_id["sem"]["conformance"].dig("semantic_lint", "passed"), "semantic-lint passed"
    assert_equal({}, by_id["stub_00"]["conformance"], "tokenizer has no conformance evidence")
    assert_equal "languages/sem.json", artifact["languages"].find { |entry| entry["id"] == "sem" }["badge"]
    by_id.each_value do |entry|
      assert_equal ConformanceBadges.entry_digest(entry), entry["entry_digest"], "#{entry['id']} entry digest"
    end
    assert(artifact["source"]["capability_matrix_receipt"]["sha256"].start_with?("sha256:"), "source receipt digest recorded")
    assert_equal sha256(File.read(File.join(root, "receipts", "format-conformance.json"))),
                 artifact["source"]["format_conformance_receipt"]["sha256"], "format receipt digest"

    code, out, err = run_main(["--root", root, "--check"])
    assert_equal 0, code, "--check exit: #{err}"
    assert(out.include?("conformance badges: OK"), "check reports ok")

    index_path = File.join(badges_dir, "index.json")
    code, out, err = run_main(["--verify", index_path, "--root", root])
    assert_equal 0, code, "--verify exit: #{err}"
    assert(out.include?("conformance badge artifact verified"), "verify reports success")

    # 1. Artifact checksum tampering fails verification and check drift.
    original_index = File.read(index_path)
    tampered = JSON.parse(original_index)
    tampered["counts"]["languages"] = 50
    write_json(index_path, tampered)
    code, _out, err = run_main(["--verify", index_path])
    assert_equal 1, code, "checksum tamper detected"
    assert(err.include?("checksum mismatch"), "checksum mismatch reported")
    code, _out, err = run_main(["--root", root, "--check"])
    assert_equal 1, code, "check detects drift"
    write_text(index_path, original_index)

    # 2. Self-consistent tampering (re-signed) is caught by semantic checks.
    tampered = JSON.parse(original_index)
    by_id = tampered["languages"].to_h { |entry| [entry["id"], entry] }
    by_id["stub_00"]["tier"] = "semantic"
    tampered["counts"]["tiers"]["tokenizer"] -= 1
    tampered["counts"]["tiers"]["semantic"] += 1
    resign(tampered)
    tampered_path = File.join(badges_dir, "tampered.json")
    write_json(tampered_path, tampered)
    code, _out, err = run_main(["--verify", tampered_path])
    assert_equal 1, code, "re-signed tier tamper detected"
    assert(err.include?("shields payload inconsistent"), "shield/tier inconsistency reported")

    [3, 4, 5].each do |index|
      tampered = JSON.parse(original_index)
      case index
      when 3
        tampered["languages"].first["capabilities"]["highlighting"] = "deferred"
        resign(tampered)
        expected = "counts do not match language entries"
      when 4
        tampered["languages"].first["entry_digest"] = "sha256:#{'0' * 64}"
        expected = "entry_digest mismatch"
      when 5
        tampered["languages"][0]["title"] = "Tampered"
        tampered["languages"][0]["entry_digest"] = ConformanceBadges.entry_digest(tampered["languages"][0])
        tampered = Semalume::CanonicalJSON.with_checksum(tampered)
        expected = "language entries do not match a fresh derivation"
      end
      write_json(tampered_path, tampered)
      code, _out, err = run_main(["--verify", tampered_path, "--root", root])
      assert_equal 1, code, "tamper case #{index} detected"
      assert(err.include?(expected), "tamper case #{index}: expected #{expected.inspect}, got:\n#{err}")
    end

    # 3. Badge endpoint tampering is detected by --check and --verify.
    endpoint = File.join(badges_dir, "languages", "stub_00.json")
    original_endpoint = File.read(endpoint)
    write_json(endpoint, { "schemaVersion" => 1, "label" => "semalume", "message" => "semantic", "color" => "brightgreen" })
    code, _out, err = run_main(["--root", root, "--check"])
    assert_equal 1, code, "endpoint drift detected"
    assert(err.include?("drift in badges/languages/stub_00.json"), "endpoint drift message")
    code, _out, err = run_main(["--verify", index_path])
    assert_equal 1, code, "endpoint mismatch detected by verify"
    assert(err.include?("badge endpoint payload does not match"), "endpoint mismatch message")
    write_text(endpoint, original_endpoint)

    # 4. Extra badge endpoint files are reported (never deleted).
    extra = File.join(badges_dir, "languages", "ghost.json")
    write_json(extra, { "schemaVersion" => 1, "label" => "semalume", "message" => "tokenizer", "color" => "blue" })
    code, _out, err = run_main(["--root", root, "--check"])
    assert_equal 1, code, "extra badge file reported"
    assert(err.include?("unexpected badge file badges/languages/ghost.json"), "extra badge message")
    File.delete(extra)

    # 5. Source receipt change invalidates the artifact until refreshed.
    format_path = File.join(root, "receipts", "format-conformance.json")
    original_format = File.read(format_path)
    write_text(format_path, original_format + " ")
    code, _out, err = run_main(["--verify", index_path, "--root", root])
    assert_equal 1, code, "source receipt digest mismatch detected"
    assert(err.include?("sha256 mismatch"), "source digest mismatch message")
    code, _out, err = run_main(["--root", root, "--check"])
    assert_equal 1, code, "check detects source receipt change"
    write_text(format_path, original_format)

    # 6. Stale capability matrix receipt blocks derivation.
    matrix_path = File.join(root, "receipts", "language-capability-matrix.json")
    original_matrix = File.read(matrix_path)
    write_text(matrix_path, original_matrix + " ")
    code, _out, err = run_main(["--root", root, "--check"])
    assert_equal 1, code, "stale matrix receipt detected"
    assert(err.include?("is stale"), "stale matrix receipt message")
    write_text(matrix_path, original_matrix)

    # Final clean state.
    code, _out, err = run_main(["--root", root, "--check"])
    assert_equal 0, code, "final check: #{err}"
    code, _out, err = run_main(["--verify", index_path, "--root", root])
    assert_equal 0, code, "final verify: #{err}"
  end
end

if $PROGRAM_NAME == __FILE__
  Dir.mktmpdir("conformance-badges-test") do |root|
    TestConformanceBadges.build_fixture(root)
    TestConformanceBadges.run_checks(root)
    puts "conformance badges self-test ok"
  end
end
