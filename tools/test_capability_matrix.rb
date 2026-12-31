#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-test for tools/capability_matrix.rb on a synthetic registry fixture:
# derivation from sources/receipts, manifest sync, tier assignment, priority
# coverage, overclaim detection, stale hash detection, conformance receipt
# validation, formatting/embedded claims and --check receipt drift.

require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require_relative "capability_matrix"

module TestCapabilityMatrix
  SYNTHETIC_TOKENS = (0...45).map { |index| format("tok_%02d", index) }.freeze
  NAMED = %w[emb fmt lnt prs sem].freeze

  module_function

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
      "title" => id,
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
        "upstream" => "test",
        "upstream_version" => "1.0.0",
        "upstream_class" => "Test::Grammar",
        "license" => "MIT"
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
    ids = NAMED + SYNTHETIC_TOKENS
    ids.each do |id|
      lang_dir = File.join(root, "languages", id)
      profile = %w[prs sem].include?(id) ? "parser" : "tokenizer"
      artifacts = {
        "grammar" => { "path" => "#{id}.parg", "source_hash" => sha256("grammar #{id}") },
        "semantics" => { "path" => "#{id}.smls", "source_hash" => sha256("smls #{id}") }
      }
      smls = +"semalume_semantics \"1.0\" language #{id} {\n  grammar \"#{id}.parg\" entry \"main\"\n"
      smls << "  embed nested with grammar \"../lnt/lnt.parg\" entry \"main\"\n" if id == "emb"
      smls << "}\n"
      write_text(File.join(lang_dir, "#{id}.smls"), smls)
      write_text(File.join(lang_dir, "#{id}.parg"), "grammar #{id} version \"1.0.0\" edition 2 {\n}\n") if profile == "parser"
      write_json(File.join(lang_dir, "corpus", "corpus.json"),
                 { "kind" => "semalume.corpus", "schema_version" => "1.0.0", "language" => id, "cases" => [] })

      if %w[lnt sem].include?(id)
        text = smll_source(id)
        write_text(File.join(lang_dir, "#{id}.smll"), text)
        write_json(File.join(lang_dir, "corpus", "semantic-cases.json"), semantic_cases(id))
        artifacts["semantic_lint"] = { "path" => "#{id}.smll", "source_hash" => sha256(text) }
      end

      write_json(File.join(lang_dir, "manifest.json"), manifest(id, profile: profile, artifacts: artifacts))
    end

    write_text(File.join(root, "formatting", "fmt.smlf"),
               "semalume_formatting \"fmt\" {\n  option indent_width 2\n}\n")
    write_json(File.join(root, "receipts", "format-conformance.json"),
               {
                 "kind" => "semalume.format-conformance-receipt",
                 "schema_version" => "1.0.0",
                 "tool" => "grammars/tools/format_conformance.rb",
                 "checks" => 2,
                 "passed" => 2,
                 "failures" => [],
                 "results" => [
                   { "name" => "fmt/document/clean: formatted", "passed" => true },
                   { "name" => "fmt/document/clean: idempotent", "passed" => true }
                 ]
               })
    entries = %w[lnt sem].map { |id| semantic_receipt_entry(id) }
    write_json(File.join(root, "receipts", "semantic-lint-conformance.json"),
               {
                 "kind" => "semalume.semantic-lint-conformance-receipt",
                 "schema_version" => "1.0.0",
                 "tool" => "grammars/tools/semantic_lint_conformance.rb",
                 "profiles" => entries.length,
                 "checks" => entries.sum { |entry| entry["checks"] },
                 "passed" => entries.sum { |entry| entry["passed"] },
                 "failures" => [],
                 "languages" => entries
               })
    write_json(File.join(root, "mapping", "priority-languages.json"),
               {
                 "kind" => "semalume.priority-languages",
                 "schema_version" => "1.0.0",
                 "selection" => "synthetic fixture",
                 "tier_target" => "semantic",
                 "languages" => ids.map { |id| { "id" => id, "group" => "test" } }
               })
    blockers = {}
    ids.each do |id|
      codes = []
      codes << "fixture-parser-blocker" unless %w[prs sem].include?(id)
      codes << "fixture-lint-blocker" unless %w[lnt sem].include?(id)
      blockers[id] = { "blockers" => codes } unless codes.empty?
    end
    write_json(File.join(root, "mapping", "semantic-depth-blockers.json"),
               {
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
                 "languages" => blockers
               })
  end

  def mutate_manifest(root, id)
    path = File.join(root, "languages", id, "manifest.json")
    data = JSON.parse(File.read(path))
    yield data
    write_json(path, data)
  end

  def run_main(args)
    out = StringIO.new
    err = StringIO.new
    old_out = $stdout
    old_err = $stderr
    begin
      $stdout = out
      $stderr = err
      [CapabilityMatrix.main(args), out.string, err.string]
    ensure
      $stdout = old_out
      $stderr = old_err
    end
  end

  def assert(condition, message)
    raise message unless condition
  end

  def assert_equal(expected, actual, message)
    return if expected == actual

    raise "#{message}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def run_checks(root)
    # 1. Sync from stale manifests and validate.
    changed, errors = CapabilityMatrix.write_manifests(root)
    assert errors.empty?, "sync errors: #{errors.join('; ')}"
    assert_equal 50, changed, "every manifest must be synced"

    matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.empty?, "clean validation errors: #{errors.join('; ')}"
    assert_equal 50, matrix["counts"]["languages"], "language count"
    assert_equal 50, matrix["counts"]["priority"]["total"], "priority total"
    assert_equal 1, matrix["counts"]["priority"]["target_met"], "priority target met"
    assert_equal({ "tokenizer" => 47, "parser" => 1, "lint" => 1, "semantic" => 1 },
                 matrix["counts"]["tiers"], "tier counts")

    by_id = matrix["languages"].each_with_object({}) { |entry, out| out[entry["id"]] = entry }
    assert_equal "semantic", by_id["sem"]["tier"], "sem tier"
    assert_equal "available", by_id["sem"]["capabilities"]["parser"], "sem parser"
    assert_equal "available", by_id["sem"]["capabilities"]["semantic_lint"], "sem lint"
    assert_equal "lint", by_id["lnt"]["tier"], "lnt tier"
    assert_equal "deferred", by_id["lnt"]["capabilities"]["parser"], "lnt parser"
    assert_equal "parser", by_id["prs"]["tier"], "prs tier"
    assert_equal "tokenizer", by_id["fmt"]["tier"], "fmt tier"
    assert_equal "available", by_id["fmt"]["capabilities"]["formatting"], "fmt formatting"
    assert_equal 2, by_id["fmt"]["evidence"]["formatting"]["checks"], "fmt formatting checks"
    assert_equal "available", by_id["emb"]["capabilities"]["embedded_languages"], "emb embedded"
    assert_equal ["embed"], by_id["emb"]["evidence"]["embedded"]["constructs"], "emb constructs"
    assert_equal "deferred", by_id["tok_00"]["capabilities"]["semantic_lint"], "tok lint deferred"
    assert_equal 16, by_id["sem"]["evidence"]["semantic_lint"]["checks"], "sem conformance checks"
    assert_equal 16, by_id["lnt"]["evidence"]["semantic_lint"]["checks"], "lnt conformance checks"
    assert_equal "generic", by_id["sem"]["navigation_mode"], "navigation mode"
    assert_equal "deferred", by_id["sem"]["capabilities"]["semantic_overlay"], "overlay deferred"
    assert_equal "mapping/semantic-depth-blockers.json", matrix["source"]["blockers"], "blockers source"
    assert_equal ["fixture-overlay-blocker"], matrix["blocker_defaults"], "blocker defaults"
    assert_equal "Parser blocker", matrix.dig("blocker_catalogue", "fixture-parser-blocker", "title"), "blocker catalogue"
    assert_equal ["fixture-overlay-blocker"], by_id["sem"]["blockers"], "sem blockers"
    assert_equal %w[fixture-lint-blocker fixture-overlay-blocker], by_id["prs"]["blockers"].sort, "prs blockers"
    assert_equal %w[fixture-overlay-blocker fixture-parser-blocker], by_id["lnt"]["blockers"].sort, "lnt blockers"
    assert_equal %w[fixture-lint-blocker fixture-overlay-blocker fixture-parser-blocker],
                 by_id["tok_00"]["blockers"].sort, "tok blocker set"
    assert_equal 50, matrix["counts"]["priority"]["blocked_languages"], "blocked priority languages"
    assert_equal({ "fixture-lint-blocker" => 48, "fixture-overlay-blocker" => 50, "fixture-parser-blocker" => 48 },
                 matrix["counts"]["priority"]["blockers_by_code"], "priority blocker counts")

    sem_manifest = JSON.parse(File.read(File.join(root, "languages", "sem", "manifest.json")))
    assert_equal "semantic", sem_manifest["capability_tier"], "synced tier"
    assert_equal "available", sem_manifest.dig("service_model", "capabilities", "parser", "status"), "synced parser claim"
    assert_equal "lsp+smp:generic", sem_manifest.dig("service_model", "capabilities", "navigation", "component"), "synced navigation claim"
    assert_equal sha256(smll_source("sem")), sem_manifest.dig("artifacts", "semantic_lint", "source_hash"), "semantic lint hash"
    assert sem_manifest.dig("service_model", "components").any? { |component| component["name"] == "semantic_lint" },
           "semantic_lint component synced"
    fmt_manifest = JSON.parse(File.read(File.join(root, "languages", "fmt", "manifest.json")))
    assert_equal "available", fmt_manifest.dig("service_model", "capabilities", "formatting", "status"), "formatting claim synced"
    emb_manifest = JSON.parse(File.read(File.join(root, "languages", "emb", "manifest.json")))
    assert_equal "available", emb_manifest.dig("service_model", "capabilities", "embedded_languages", "status"), "embedded claim synced"

    # 2. Receipt write / check / drift.
    receipt = File.join(root, "receipts", "language-capability-matrix.json")
    code, = run_main(["--root", root, "--write", "--receipt", receipt])
    assert_equal 0, code, "--write exit"
    assert File.file?(receipt), "receipt written"
    code, = run_main(["--root", root, "--check", "--receipt", receipt])
    assert_equal 0, code, "--check clean exit"
    File.write(receipt, File.read(receipt) + " ")
    code, _out, err = run_main(["--root", root, "--check", "--receipt", receipt])
    assert_equal 1, code, "--check drift exit"
    assert err.include?("drift"), "--check drift message"
    code, = run_main(["--root", root, "--write", "--receipt", receipt])
    assert_equal 0, code, "--write restore exit"

    # 3. Overclaim detection for semantic_lint / tier, repaired by sync.
    mutate_manifest(root, "tok_00") do |data|
      data["service_model"]["capabilities"]["semantic_lint"] = { "status" => "available", "component" => "semantic_lint" }
      data["capability_tier"] = "semantic"
    end
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("tok_00") && error.include?("semantic_lint") }, "semantic_lint overclaim"
    assert errors.any? { |error| error.include?("tok_00") && error.include?("capability_tier") }, "tier overclaim"
    changed, errors = CapabilityMatrix.write_manifests(root)
    assert errors.empty? && changed == 1, "overclaim repair"
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.empty?, "post-repair validation: #{errors.join('; ')}"

    # 4. Semantic overlay overclaim.
    mutate_manifest(root, "tok_01") do |data|
      data["service_model"]["capabilities"]["semantic_overlay"] = { "status" => "available" }
    end
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("tok_01") && error.include?("semantic_overlay") }, "overlay overclaim"
    CapabilityMatrix.write_manifests(root)

    # 4b. Highlighting claim without the corpus artifact is an overclaim.
    corpus_path = File.join(root, "languages", "tok_03", "corpus", "corpus.json")
    original_corpus = File.read(corpus_path)
    FileUtils.rm(corpus_path)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("tok_03: missing corpus/corpus.json") }, "missing corpus detection"
    assert errors.any? { |error| error.include?("tok_03: manifest capability highlighting is available but derived status is \"deferred\"") },
           "highlighting overclaim detection"
    write_text(corpus_path, original_corpus)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.empty?, "post corpus restore: #{errors.join('; ')}"

    # 5. Stale manifest semantic_lint source hash.
    mutate_manifest(root, "sem") do |data|
      data["artifacts"]["semantic_lint"]["source_hash"] = sha256("stale")
    end
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("sem: manifest artifacts.semantic_lint.source_hash is stale") }, "stale hash"
    changed, errors = CapabilityMatrix.write_manifests(root)
    assert errors.empty? && changed == 1, "stale hash repair"
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.empty?, "post hash repair: #{errors.join('; ')}"

    # 6. Missing semantic-lint component.
    mutate_manifest(root, "sem") do |data|
      data["service_model"]["components"] = data["service_model"]["components"].reject { |c| c["name"] == "semantic_lint" }
    end
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("sem: manifest service_model.components missing semantic_lint component") }, "missing component"
    CapabilityMatrix.write_manifests(root)

    # 7. Conformance receipt failure and missing fixture coverage.
    receipt_path = File.join(root, "receipts", "semantic-lint-conformance.json")
    receipt_data = JSON.parse(File.read(receipt_path))
    original_receipt = JSON.pretty_generate(receipt_data) + "\n"
    sem_entry = receipt_data["languages"].find { |entry| entry["language"] == "sem" }
    sem_entry["results"][0]["passed"] = false
    sem_entry["passed"] -= 1
    sem_entry["failures"] = ["compiled profile passes static validation"]
    receipt_data["passed"] -= 1
    receipt_data["failures"] = ["sem: compiled profile passes static validation"]
    write_json(receipt_path, receipt_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("sem: semantic_lint: conformance check failed \"compiled profile passes static validation\"") }, "failed check detection"
    assert errors.any? { |error| error.include?("sem: semantic_lint: conformance failures present") }, "failure list detection"

    receipt_data = JSON.parse(original_receipt)
    sem_entry = receipt_data["languages"].find { |entry| entry["language"] == "sem" }
    removed = sem_entry["results"].pop
    sem_entry["checks"] -= 1
    sem_entry["passed"] -= 1
    receipt_data["checks"] -= 1
    receipt_data["passed"] -= 1
    write_json(receipt_path, receipt_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("sem: semantic_lint: conformance missing check #{removed['name'].inspect}") }, "missing case check detection"
    write_text(receipt_path, original_receipt)

    # 8. Formatting receipt failure: derived status deferred, manifest mismatch.
    format_path = File.join(root, "receipts", "format-conformance.json")
    format_data = JSON.parse(File.read(format_path))
    original_format = JSON.pretty_generate(format_data) + "\n"
    format_data["results"][0]["passed"] = false
    format_data["passed"] -= 1
    format_data["failures"] = ["fmt/document/clean: formatted"]
    write_json(format_path, format_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("fmt: manifest capability formatting") }, "formatting claim mismatch"
    write_text(format_path, original_format)

    # 9. Priority language not in registry.
    priority_path = File.join(root, "mapping", "priority-languages.json")
    priority_data = JSON.parse(File.read(priority_path))
    original_priority = JSON.pretty_generate(priority_data) + "\n"
    extra = priority_data["languages"].first.dup
    extra["id"] = "ghost_language"
    priority_data["languages"] << extra
    write_json(priority_path, priority_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("ghost_language is not in the registry") }, "unknown priority detection"
    write_text(priority_path, original_priority)

    # 10. Parser profile without projection block.
    prs_path = File.join(root, "languages", "prs", "manifest.json")
    original_prs = JSON.parse(File.read(prs_path))
    removed_projection = original_prs.delete("projection")
    write_json(prs_path, original_prs)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("prs: parser profile missing projection block") }, "missing projection detection"
    assert errors.any? { |error| error.include?("prs: manifest schema:") }, "schema projection requirement"
    original_prs["projection"] = removed_projection
    write_json(prs_path, original_prs)

    # 11. Malformed .smll source is a source error.
    write_text(File.join(root, "languages", "lnt", "lnt.smll"), "not a semantic lint profile\n")
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("lnt: semantic_lint:") }, "malformed profile detection"
    write_text(File.join(root, "languages", "lnt", "lnt.smll"), smll_source("lnt"))
    CapabilityMatrix.write_manifests(root)

    # 12. Stale conformance receipt entry for a language without .smll.
    receipt_data = JSON.parse(original_receipt)
    receipt_data["languages"] << semantic_receipt_entry("tok_02")
    write_json(receipt_path, receipt_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("entry for tok_02 has no languages/tok_02/tok_02.smll") }, "stale receipt entry detection"
    write_text(receipt_path, original_receipt)

    # 13. Deferred priority capability without a blocker.
    blockers_path = File.join(root, "mapping", "semantic-depth-blockers.json")
    blockers_data = JSON.parse(File.read(blockers_path))
    original_blockers = JSON.pretty_generate(blockers_data) + "\n"
    blockers_data["languages"].delete("lnt")
    write_json(blockers_path, blockers_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("lnt: priority parser is deferred but has no matching blocker") }, "missing blocker detection"
    write_text(blockers_path, original_blockers)

    # 14. Blocker still listed for an available priority capability.
    blockers_data = JSON.parse(original_blockers)
    blockers_data["languages"]["sem"] = { "blockers" => ["fixture-parser-blocker"] }
    write_json(blockers_path, blockers_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("sem: priority parser is available but blocker(s) remain") }, "stale blocker detection"
    write_text(blockers_path, original_blockers)

    # 15. Unknown blocker code and non-priority language entry.
    blockers_data = JSON.parse(original_blockers)
    blockers_data["languages"]["lnt"]["blockers"] << "ghost-blocker"
    blockers_data["languages"]["ghost_language"] = { "blockers" => ["fixture-lint-blocker"] }
    write_json(blockers_path, blockers_data)
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.any? { |error| error.include?("blocker \"ghost-blocker\" is not in blocker_catalogue") }, "unknown blocker code detection"
    assert errors.any? { |error| error.include?("language ghost_language is not in mapping/priority-languages.json") }, "non-priority blocker detection"
    write_text(blockers_path, original_blockers)

    # Final clean state.
    _matrix, _entries, errors = CapabilityMatrix.validate(root)
    assert errors.empty?, "final validation errors: #{errors.join('; ')}"
  end
end

if $PROGRAM_NAME == __FILE__
  Dir.mktmpdir("capability-matrix-test") do |root|
    TestCapabilityMatrix.build_fixture(root)
    TestCapabilityMatrix.run_checks(root)
    puts "capability matrix self-test ok"
  end
end
