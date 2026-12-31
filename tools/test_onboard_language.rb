#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-test for tools/onboard_language.rb (semalume/grammars#230): builds a
# synthetic registry fixture, runs the dry-run contribution fixtures
# (fixtures/onboarding/dry_run and fixtures/onboarding/dry_run_parser) through
# the one-command onboarding flow, and checks the static gates, receipts,
# capability-matrix synchronization, migration scaffolds and drift detection.
#
#   ruby tools/test_onboard_language.rb
#
# The optional reference-engine corpus build test runs only when
# SEMALUME_RUBY and SEMALUME_RS_BIN point at a semalume-ruby checkout and a
# semalume-rs binary (skipped in CI, like the ecosystem importer compile test).

require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require_relative "onboard_language"

module TestOnboardLanguage
  class AssertionFailed < StandardError; end

  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "fixtures", "onboarding", "dry_run")
  PARSER_FIXTURE = File.join(ROOT, "fixtures", "onboarding", "dry_run_parser")
  STUB_COUNT = 50
  COMMIT = "1" * 40

  module_function

  def assert(condition, message = "assertion failed")
    raise AssertionFailed, message unless condition
  end

  def assert_equal(expected, actual, message = nil)
    return if expected == actual

    raise AssertionFailed, "#{message || 'not equal'}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def assert_includes(collection, value, message = nil)
    return if collection.include?(value)

    raise AssertionFailed, "#{message || 'missing value'}: #{value.inspect} not in #{collection.inspect}"
  end

  def sha256(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def write_json(path, data)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.pretty_generate(data) + "\n")
  end

  def stub_smls(id)
    <<~SMLS
      semalume_semantics "1.0" language #{id} {
        grammar "#{id}.parg" entry "main"
        rule token -> scope entity.name
      }
    SMLS
  end

  def build_registry(root)
    FileUtils.mkdir_p(root)
    FileUtils.cp_r(File.join(ROOT, "schema"), File.join(root, "schema"))
    FileUtils.mkdir_p(File.join(root, "vocabulary"))
    FileUtils.cp(File.join(ROOT, "vocabulary", "semalume-vocabulary.json"),
                 File.join(root, "vocabulary", "semalume-vocabulary.json"))

    mapping = {
      "kind" => "semalume.parsanol-grammars",
      "schema_version" => "1.0.0",
      "source" => {
        "repository" => "parsanol/grammars", "branch" => "main", "commit" => COMMIT,
        "units" => 1, "lite_grammars" => STUB_COUNT
      },
      "languages" => {},
      "units" => {}
    }
    priority = {
      "kind" => "semalume.priority-languages",
      "schema_version" => "1.0.0",
      "selection" => "synthetic fixture",
      "tier_target" => "semantic",
      "languages" => []
    }

    stubs = (0...STUB_COUNT).map { |index| format("stub_%02d", index) }
    stubs.each do |id|
      dir = File.join(root, "languages", id)
      FileUtils.mkdir_p(File.join(dir, "corpus"))
      smls = stub_smls(id)
      parg = "grammar #{id} version \"1.0.0\" edition 2 {\n}\n"
      File.write(File.join(dir, "#{id}.smls"), smls)
      File.write(File.join(dir, "#{id}.parg"), parg)
      cases = [{ "name" => "sample", "tags" => ["valid"], "input" => "x" }]
      corpus = {
        "kind" => "semalume.corpus", "schema_version" => "1.0.0", "language" => id,
        "artifacts" => { "grammar_checksum" => sha256(parg), "semantics_checksum" => sha256(smls) },
        "cases" => [{
          "name" => "sample", "input" => "x", "tags" => ["valid"],
          "tokens" => [{ "offset" => 0, "length" => 1, "line" => 1, "column" => 1, "role" => "entity.name", "modifiers" => [] }]
        }]
      }
      write_json(File.join(dir, "corpus", "cases.json"), cases)
      write_json(File.join(dir, "corpus", "corpus.json"), corpus)
      manifest = {
        "kind" => "semalume.language", "schema_version" => "1.0.0", "id" => id,
        "title" => id, "description" => "Stub #{id} for the onboarding self-test.",
        "version" => "1.0.0", "aliases" => [], "filenames" => ["*.#{id}"], "mimetypes" => [],
        "entries" => [{ "name" => "main", "grammar_entry" => "main" }], "default_entry" => "main",
        "artifacts" => {
          "grammar" => { "path" => "#{id}.parg", "source_hash" => sha256(parg) },
          "semantics" => { "path" => "#{id}.smls", "source_hash" => sha256(smls) }
        },
        "vocabulary_version" => "1.0.0",
        "service_model" => {
          "capabilities" => {
            "highlighting" => { "status" => "available", "component" => "syntax+classification" },
            "diagnostics" => { "status" => "available" },
            "recovery" => { "status" => "available" },
            "embedded_languages" => { "status" => "not-applicable" },
            "formatting" => { "status" => "deferred" }
          }
        },
        "provenance" => {
          "upstream" => "test", "upstream_version" => "1.0.0", "upstream_class" => "Test::Lexer",
          "license" => "MIT", "attribution" => "Synthetic onboarding fixture.", "pygments_notice" => false,
          "ported_by" => "Semalume contributors", "ported_at" => "2026-12-31", "deviations" => []
        },
        "license" => "MIT",
        "corpus" => "corpus/corpus.json",
        "tags" => ["language", "fixture"],
        "grammar_source" => {
          "repository" => "parsanol/grammars", "branch" => "main", "commit" => COMMIT,
          "profile" => "tokenizer", "path" => "lite/grammars/#{id}.parg", "sha256" => sha256(parg)
        }
      }
      write_json(File.join(dir, "manifest.json"), manifest)
      mapping["languages"][id] = {
        "tokenizer" => {
          "repository" => "parsanol/grammars", "profile" => "tokenizer",
          "path" => "lite/grammars/#{id}.parg", "sha256" => sha256(parg)
        },
        "deep" => nil, "deep_candidates" => [], "active" => "tokenizer"
      }
      priority["languages"] << { "id" => id, "group" => "test" }
    end

    write_json(File.join(root, "mapping", "parsanol-grammars.json"), mapping)
    write_json(File.join(root, "mapping", "priority-languages.json"), priority)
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
      "languages" => priority["languages"].to_h do |entry|
        [entry["id"], { "blockers" => %w[fixture-parser-blocker fixture-lint-blocker] }]
      end
    })
    write_json(File.join(root, "receipts", "semantic-lint-conformance.json"), {
      "kind" => "semalume.semantic-lint-conformance-receipt", "schema_version" => "1.0.0",
      "tool" => "grammars/tools/semantic_lint_conformance.rb",
      "profiles" => 0, "checks" => 0, "passed" => 0, "failures" => [], "languages" => []
    })
    write_json(File.join(root, "receipts", "format-conformance.json"), {
      "kind" => "semalume.format-conformance-receipt", "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_conformance.rb",
      "checks" => 0, "passed" => 0, "failures" => [], "results" => []
    })

    changed, errors = CapabilityMatrix.write_manifests(root)
    raise "fixture sync failed: #{errors.join('; ')}" unless errors.empty?
    raise "fixture sync touched #{changed} manifests" unless changed == STUB_COUNT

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
      [Onboarding.main(args), out.string, err.string]
    ensure
      $stdout = old_out
      $stderr = old_err
    end
  end

  def expect_check_failure(root, id, fragment, extra: [])
    code, _out, err = run_main(["--language", id, "--root", root, "--check"] + extra)
    assert(code != 0, "expected --check failure containing #{fragment.inspect}, got exit 0")
    assert(err.include?(fragment), "expected error to contain #{fragment.inspect}, got:\n#{err}")
    code
  end

  # ------------------------------------------------------------------
  # Tests
  # ------------------------------------------------------------------

  def test_dry_run_contribution_fixture
    Dir.mktmpdir("onboard-dry-run-test") do |tmp|
      root = build_registry(File.join(tmp, "root"))
      staged = File.join(tmp, "staged")
      mapping_before = File.read(File.join(root, "mapping", "parsanol-grammars.json"))
      matrix_before = File.read(File.join(root, "receipts", "language-capability-matrix.json"))

      code, out, err = run_main(["--language", "demo", "--from", "fixture", "--input", FIXTURE,
                                 "--root", root, "--dry-run", "--out", staged])
      assert_equal 0, code, "dry-run exit (stderr: #{err})"
      assert(out.include?("onboarding dry-run: staged registry"), "dry-run reports the staging root")
      assert(!File.exist?(File.join(root, "languages", "demo")), "dry-run must not create the language in --root")
      assert(!File.exist?(File.join(root, "receipts", "onboarding")), "dry-run must not write receipts in --root")
      assert_equal mapping_before, File.read(File.join(root, "mapping", "parsanol-grammars.json")), "dry-run mapping untouched"
      assert_equal matrix_before, File.read(File.join(root, "receipts", "language-capability-matrix.json")),
                   "dry-run capability receipt untouched"

      %w[languages/demo/manifest.json languages/demo/demo.smls languages/demo/demo.parg
         languages/demo/corpus/cases.json languages/demo/corpus/corpus.json
         receipts/onboarding/demo.json receipts/language-capability-matrix.json].each do |relative|
        assert(File.file?(File.join(staged, relative)), "staged #{relative} exists")
      end

      manifest = JSON.parse(File.read(File.join(staged, "languages", "demo", "manifest.json")))
      assert_equal "demo", manifest["id"]
      assert_equal "tokenizer", manifest["capability_tier"]
      assert_equal "available", manifest.dig("service_model", "capabilities", "highlighting", "status")
      assert_equal "available", manifest.dig("service_model", "capabilities", "diagnostics", "status")
      assert_equal sha256(File.read(File.join(FIXTURE, "demo.parg"))), manifest.dig("grammar_source", "sha256")
      assert_equal "MIT", manifest.dig("provenance", "license").first
      assert_equal "semalume-onboarding-fixture", manifest.dig("provenance", "upstream")

      mapping = JSON.parse(File.read(File.join(staged, "mapping", "parsanol-grammars.json")))
      assert(mapping["languages"].key?("demo"), "mapping entry added for the contributed language")
      assert_equal "tokenizer", mapping.dig("languages", "demo", "active")

      matrix = JSON.parse(File.read(File.join(staged, "receipts", "language-capability-matrix.json")))
      entry = matrix["languages"].find { |item| item["id"] == "demo" }
      assert(!entry.nil?, "capability matrix receipt includes the contributed language")
      assert_equal "tokenizer", entry["tier"]

      receipt = JSON.parse(File.read(File.join(staged, "receipts", "onboarding", "demo.json")))
      assert_equal "semalume.onboarding-receipt", receipt["kind"]
      assert_equal "demo", receipt["language"]
      assert_equal Semalume::CanonicalJSON.checksum(receipt), receipt["checksum"], "receipt checksum"
      assert_equal sha256(File.read(File.join(staged, "languages", "demo", "demo.smls"))), receipt.dig("sources", "bindings")
      assert_equal sha256(File.read(File.join(staged, "languages", "demo", "corpus", "corpus.json"))), receipt.dig("sources", "corpus")
      assert(receipt["checks"].any? { |check| check["name"] == "capability-matrix" }, "receipt records capability matrix check")

      code, _out, err = run_main(["--language", "demo", "--root", staged, "--check", "--require-receipt"])
      assert_equal 0, code, "staged registry passes --check --require-receipt: #{err}"
    end
  end

  def test_write_and_check_flow
    Dir.mktmpdir("onboard-write-test") do |tmp|
      root = build_registry(File.join(tmp, "root"))
      code, _out, err = run_main(["--language", "demo", "--from", "fixture", "--input", FIXTURE,
                                  "--root", root, "--write"])
      assert_equal 0, code, "write exit: #{err}"
      assert(File.file?(File.join(root, "languages", "demo", "manifest.json")), "manifest written")
      assert(File.file?(File.join(root, "receipts", "onboarding", "demo.json")), "onboarding receipt written")

      code, out, err = run_main(["--language", "demo", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code, "check exit: #{err}"
      assert(out.include?("demo ok"), "check reports success")
      assert(out.include?("onboarding receipt current"), "check reports receipt current")

      # Engine checks are skipped without a semalume-rs binary / artifacts dir.
      code, out, = run_main(["--language", "demo", "--root", root, "--check", "--json"])
      assert_equal 0, code
      report = JSON.parse(out)
      names = report.first["checks"].map { |check| check["name"] }
      assert_includes(names, "projection-extraction")
      assert_includes(names, "corpus-token-replay")
      projection = report.first["checks"].find { |check| check["name"] == "projection-extraction" }
      assert(projection["detail"].include?("skipped"), "engine projection check skipped without semalume-rs")

      # A second --write without --from refreshes a stale/damaged receipt.
      receipt_path = File.join(root, "receipts", "onboarding", "demo.json")
      original = File.read(receipt_path)
      receipt = JSON.parse(original)
      receipt["tier"] = "semantic"
      File.write(receipt_path, JSON.pretty_generate(receipt) + "\n")
      expect_check_failure(root, "demo", "onboarding receipt")
      code, _out, err = run_main(["--language", "demo", "--root", root, "--write"])
      assert_equal 0, code, "receipt refresh write: #{err}"
      assert(!File.read(receipt_path).include?("\"tier\": \"semantic\""), "receipt refreshed")
      code, = run_main(["--language", "demo", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code

      # Extending an existing language: edit the bindings, refresh the
      # manifest hash and receipt with --write, then re-check.
      smls_path = File.join(root, "languages", "demo", "demo.smls")
      extended = File.read(smls_path).sub("rule t_print -> scope other", "rule t_print -> scope keyword")
      File.write(smls_path, extended)
      expect_check_failure(root, "demo", "artifacts.semantics.source_hash mismatch")
      code, _out, err = run_main(["--language", "demo", "--root", root, "--write"])
      assert_equal 0, code, "extension write exit: #{err}"
      manifest = JSON.parse(File.read(File.join(root, "languages", "demo", "manifest.json")))
      assert_equal sha256(extended), manifest.dig("artifacts", "semantics", "source_hash"), "semantics hash refreshed"
      code, _out, err = run_main(["--language", "demo", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code, "extension check exit: #{err}"
    end
  end

  def test_parser_profile_fixture
    Dir.mktmpdir("onboard-parser-test") do |tmp|
      root = build_registry(File.join(tmp, "root"))
      code, _out, err = run_main(["--language", "demo_parser", "--from", "fixture", "--input", PARSER_FIXTURE,
                                  "--root", root, "--write"])
      assert_equal 0, code, "parser write exit: #{err}"
      manifest_path = File.join(root, "languages", "demo_parser", "manifest.json")
      manifest = JSON.parse(File.read(manifest_path))
      assert_equal "parser", manifest["capability_tier"]
      assert_equal "available", manifest.dig("service_model", "capabilities", "parser", "status")
      assert_equal "semalume-rs tailor", manifest.dig("projection", "tool")
      assert(File.file?(File.join(root, "languages", "demo_parser", "demo_parser.parg")), "derived grammar written")
      assert_equal "parser", JSON.parse(File.read(File.join(root, "mapping", "parsanol-grammars.json"))).dig("languages", "demo_parser", "active")

      code, _out, err = run_main(["--language", "demo_parser", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code, "parser check exit: #{err}"

      manifest_original = File.read(manifest_path)
      smls_path = File.join(root, "languages", "demo_parser", "demo_parser.smls")
      smls_original = File.read(smls_path)
      begin
        # Static projection checks: derived grammar hash drift.
        mutated = JSON.parse(manifest_original)
        mutated["projection"]["derived_grammar_sha256"] = "sha256:#{'0' * 64}"
        File.write(manifest_path, JSON.pretty_generate(mutated) + "\n")
        expect_check_failure(root, "demo_parser", "projection.derived_grammar_sha256")

        # Bindings hash drift against the projection block.
        mutated_smls = smls_original.sub("rule space_token -> scope whitespace\n", "")
        File.write(smls_path, mutated_smls)
        mutated_manifest = JSON.parse(manifest_original)
        mutated_manifest["artifacts"]["semantics"]["source_hash"] = sha256(mutated_smls)
        File.write(manifest_path, JSON.pretty_generate(mutated_manifest) + "\n")
        expect_check_failure(root, "demo_parser", "projection.bindings_sha256")

        # Unknown role detection through the same static bindings gate.
        unknown_role = smls_original.sub("scope whitespace", "scope not_a_role")
        File.write(smls_path, unknown_role)
        mutated_manifest = JSON.parse(manifest_original)
        mutated_manifest["artifacts"]["semantics"]["source_hash"] = sha256(unknown_role)
        File.write(manifest_path, JSON.pretty_generate(mutated_manifest) + "\n")
        expect_check_failure(root, "demo_parser", "unknown semantic role \"not_a_role\"")
      ensure
        File.write(smls_path, smls_original)
        File.write(manifest_path, manifest_original)
      end

      code, = run_main(["--language", "demo_parser", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code, "restored parser language passes"
    end
  end

  def test_static_negative_cases
    Dir.mktmpdir("onboard-negative-test") do |tmp|
      root = build_registry(File.join(tmp, "root"))
      code, _out, err = run_main(["--language", "demo", "--from", "fixture", "--input", FIXTURE,
                                  "--root", root, "--write"])
      assert_equal 0, code, "baseline write exit: #{err}"
      manifest_path = File.join(root, "languages", "demo", "manifest.json")
      smls_path = File.join(root, "languages", "demo", "demo.smls")
      cases_path = File.join(root, "languages", "demo", "corpus", "cases.json")
      corpus_path = File.join(root, "languages", "demo", "corpus", "corpus.json")
      mapping_path = File.join(root, "mapping", "parsanol-grammars.json")
      matrix_path = File.join(root, "receipts", "language-capability-matrix.json")
      receipt_path = File.join(root, "receipts", "onboarding", "demo.json")

      manifest_original = File.read(manifest_path)
      smls_original = File.read(smls_path)
      cases_original = File.read(cases_path)
      corpus_original = File.read(corpus_path)
      mapping_original = File.read(mapping_path)
      matrix_original = File.read(matrix_path)
      receipt_original = File.read(receipt_path)

      begin
        # 1. Provenance: missing attribution.
        mutated = JSON.parse(manifest_original)
        mutated["provenance"].delete("attribution")
        File.write(manifest_path, JSON.pretty_generate(mutated) + "\n")
        expect_check_failure(root, "demo", "provenance.attribution missing")
        File.write(manifest_path, manifest_original)

        # 2. Provenance: Rouge license/notice obligation.
        mutated = JSON.parse(manifest_original)
        mutated["provenance"]["upstream"] = "rouge"
        mutated["provenance"]["upstream_version"] = "5.1.0"
        mutated["provenance"]["attribution"] = "Port based on Rouge 5.1.0 (BSD-2-Clause)."
        mutated["provenance"]["license"] = ["BSD-2-Clause"]
        mutated["license"] = ["BSD-2-Clause"]
        File.write(manifest_path, JSON.pretty_generate(mutated) + "\n")
        expect_check_failure(root, "demo", "Rouge provenance must carry the MIT license notice")
        File.write(manifest_path, manifest_original)

        # 3. Manifest license mismatch vs provenance license.
        mutated = JSON.parse(manifest_original)
        mutated["license"] = ["Apache-2.0"]
        File.write(manifest_path, JSON.pretty_generate(mutated) + "\n")
        expect_check_failure(root, "demo", "does not match provenance license")
        File.write(manifest_path, manifest_original)

        # 4. Stale artifact source hash.
        mutated = JSON.parse(manifest_original)
        mutated["artifacts"]["semantics"]["source_hash"] = sha256("stale")
        File.write(manifest_path, JSON.pretty_generate(mutated) + "\n")
        expect_check_failure(root, "demo", "artifacts.semantics.source_hash mismatch")
        File.write(manifest_path, manifest_original)

        # 5. Mapping grammar_source pin mismatch.
        mapping = JSON.parse(mapping_original)
        mapping["languages"]["demo"]["tokenizer"]["sha256"] = sha256("other grammar")
        File.write(mapping_path, JSON.pretty_generate(mapping) + "\n")
        expect_check_failure(root, "demo", "grammar_source.sha256")
        File.write(mapping_path, mapping_original)

        # 6. cases.json out of sync with corpus.json.
        cases = JSON.parse(cases_original)
        cases.pop
        File.write(cases_path, JSON.pretty_generate(cases) + "\n")
        expect_check_failure(root, "demo", "cases.json out of sync with corpus.json")
        File.write(cases_path, cases_original)

        # 7. Corpus token with unknown role.
        corpus = JSON.parse(corpus_original)
        corpus["cases"].first["tokens"].first["role"] = "not.a.role"
        File.write(corpus_path, JSON.pretty_generate(corpus) + "\n")
        expect_check_failure(root, "demo", "unknown semantic role \"not.a.role\"")
        File.write(corpus_path, corpus_original)

        # 8. Unknown role in bindings (with consistent manifest hash).
        mutated_smls = smls_original.sub("scope keyword.control", "scope not_a_role")
        File.write(smls_path, mutated_smls)
        mutated = JSON.parse(manifest_original)
        mutated["artifacts"]["semantics"]["source_hash"] = sha256(mutated_smls)
        File.write(manifest_path, JSON.pretty_generate(mutated) + "\n")
        expect_check_failure(root, "demo", "unknown semantic role \"not_a_role\"")
        File.write(smls_path, smls_original)
        File.write(manifest_path, manifest_original)

        # 9. Capability matrix receipt drift.
        File.write(matrix_path, matrix_original + " ")
        expect_check_failure(root, "demo", "capability matrix receipt is stale")
        File.write(matrix_path, matrix_original)

        # 10. Onboarding receipt checksum/content drift.
        receipt = JSON.parse(receipt_original)
        receipt["tier"] = "semantic"
        File.write(receipt_path, JSON.pretty_generate(receipt) + "\n")
        expect_check_failure(root, "demo", "onboarding receipt")
        File.write(receipt_path, receipt_original)

        # 11. Missing onboarding receipt with --require-receipt.
        File.delete(receipt_path) if File.file?(receipt_path)
        expect_check_failure(root, "demo", "missing onboarding receipt", extra: ["--require-receipt"])
      ensure
        File.write(manifest_path, manifest_original)
        File.write(smls_path, smls_original)
        File.write(cases_path, cases_original)
        File.write(corpus_path, corpus_original)
        File.write(mapping_path, mapping_original)
        File.write(matrix_path, matrix_original)
        File.write(receipt_path, receipt_original)
      end

      code, = run_main(["--language", "demo", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code, "restored language passes"
    end
  end

  def test_migration_scaffolds
    vocabulary = Onboarding.load_vocabulary(ROOT)
    roles = vocabulary["roles"]

    antlr = Onboarding.migration_role_map("antlr", File.join(ROOT, "fixtures", "ecosystem", "antlr", "SampleLexer.g4"), "sample")
    assert(antlr["smls"].include?("rule t_if -> scope keyword.control"), "ANTLR scaffold binds keywords")
    assert(antlr["parg"].include?("entry main: document"), "ANTLR scaffold emits the PARG entry")
    assert(Onboarding.parg_captures(antlr["parg"]).include?("t_identifier"), "ANTLR captures extracted from the PARG scaffold")
    parsed, errors = Onboarding.parse_smls(antlr["smls"])
    assert_equal [], errors, "ANTLR scaffold bindings parse"
    assert(parsed["bindings"].all? { |binding| roles.include?(binding["role"]) }, "ANTLR roles are vocabulary roles")

    textmate = Onboarding.migration_role_map("textmate", File.join(ROOT, "fixtures", "ecosystem", "textmate", "scopes.txt"), "sample")
    assert_equal "keyword.control", textmate["role_map"]["keyword.control"]
    assert_equal "comment.line", textmate["role_map"]["comment.line"]

    treesitter = Onboarding.migration_role_map("treesitter", File.join(ROOT, "fixtures", "ecosystem", "treesitter", "highlights.scm"), "sample")
    assert_equal "comment", treesitter["role_map"]["comment"]
    assert_equal "entity.name.function", treesitter["role_map"]["function"]

    prism = Onboarding.migration_role_map("prism", File.join(ROOT, "fixtures", "ecosystem", "prism", "tokens.txt"), "sample")
    assert_equal "keyword", prism["role_map"]["keyword"]
    assert_equal "entity.name.class", prism["role_map"]["class.name"]

    lezer = Onboarding.migration_role_map("lezer", File.join(ROOT, "fixtures", "ecosystem", "lezer", "tags.txt"), "sample")
    assert_equal "keyword", lezer["role_map"]["keyword"]

    parg = <<~PARG
      grammar Sample version "1.0.0" edition 2 {
        kw = ( "let" ) as keyword_control
        num = ( %x30-39 + ) as number_integer
        doc = ( "#" ) as comment_block_documentation
        str = ( "'" ) as string_quoted_double
      }
    PARG
    captures = Onboarding.parg_captures(parg)
    assert_equal %w[keyword_control number_integer comment_block_documentation string_quoted_double], captures
    smls = Onboarding.scaffold_smls("sample", "sample.parg", "main", captures, treesitter["role_map"], roles)
    parsed, errors = Onboarding.parse_smls(smls)
    assert_equal [], errors, "scaffolded bindings parse"
    bound = parsed["bindings"].to_h { |binding| [binding["selector"], binding["role"]] }
    assert_equal "keyword.control", bound["keyword_control"]
    assert_equal "number.integer", bound["number_integer"]
    assert_equal "comment.documentation", bound["comment_block_documentation"]
    assert_equal "string.quoted.double", bound["string_quoted_double"]

    Dir.mktmpdir("onboard-migrate-test") do |tmp|
      pygments_path = File.join(tmp, "pygments-lexer.json")
      File.write(pygments_path, JSON.generate({
        "upstream_version" => "2.20.0", "upstream_class" => "pygments.lexers.textfmts.FooLexer",
        "upstream_file" => "pygments/lexers/textfmts.py", "upstream_tag" => "foo",
        "upstream_checksum" => "sha256:#{'a' * 64}",
        "filenames" => ["*.foo"], "aliases" => ["foo"], "mimetypes" => ["text/x-foo"]
      }))
      contribution = Onboarding.load_contribution({ from: "pygments", input: pygments_path }, "foo")
      provenance = contribution["metadata"]["provenance"]
      assert_equal "pygments", provenance["upstream"]
      assert_includes(provenance["license"], "BSD-2-Clause")
      assert_equal true, provenance["pygments_notice"]
      assert(provenance["attribution"].include?("Pygments 2.20.0"), "Pygments attribution names upstream and version")
      assert_equal ["*.foo"], contribution["metadata"]["filenames"]

      rouge_path = File.join(tmp, "rouge-lexer.json")
      File.write(rouge_path, JSON.generate({
        "upstream_version" => "5.1.0", "upstream_class" => "Rouge::Lexers::Foo",
        "upstream_file" => "lib/rouge/lexers/foo.rb", "upstream_tag" => "foo"
      }))
      contribution = Onboarding.load_contribution({ from: "rouge", input: rouge_path }, "foo")
      provenance = contribution["metadata"]["provenance"]
      assert_equal "rouge", provenance["upstream"]
      assert_includes(provenance["license"], "MIT")
      assert_equal true, provenance["pygments_notice"]
      assert(provenance["attribution"].include?("Rouge 5.1.0"), "Rouge attribution names upstream and version")
    end
  end

  def test_build_corpus_with_engine
    semalume_ruby = ENV["SEMALUME_RUBY"]
    semalume_bin = ENV["SEMALUME_RS_BIN"]
    unless semalume_ruby && semalume_bin && File.file?(File.join(semalume_ruby, "exe", "semalume")) && File.executable?(semalume_bin)
      @skipped << "test_build_corpus_with_engine: set SEMALUME_RUBY and SEMALUME_RS_BIN to run"
      return
    end

    Dir.mktmpdir("onboard-build-test") do |tmp|
      root = build_registry(File.join(tmp, "root"))
      fixture_cases = File.join(tmp, "cases.json")
      FileUtils.cp(File.join(FIXTURE, "cases.json"), fixture_cases)
      contribution_path = File.join(tmp, "contribution.json")
      raw = JSON.parse(File.read(File.join(FIXTURE, "contribution.json")))
      raw["files"].delete("corpus")
      File.write(contribution_path, JSON.pretty_generate(raw) + "\n")
      %w[demo.parg demo.smls cases.json].each { |name| FileUtils.cp(File.join(FIXTURE, name), File.join(tmp, name)) }

      code, _out, err = run_main(["--language", "demo", "--from", "fixture", "--input", tmp,
                                  "--root", root, "--write", "--build-corpus",
                                  "--semalume-ruby", semalume_ruby, "--semalume-bin", semalume_bin])
      assert_equal 0, code, "build-corpus write exit: #{err}"
      built = JSON.parse(File.read(File.join(root, "languages", "demo", "corpus", "corpus.json")))
      committed = JSON.parse(File.read(File.join(FIXTURE, "corpus.json")))
      assert_equal committed["cases"].map { |test_case| test_case["name"] }, built["cases"].map { |test_case| test_case["name"] }
      assert_equal committed["cases"].map { |test_case| test_case["tokens"] }, built["cases"].map { |test_case| test_case["tokens"] },
                   "reference engine reproduces the committed fixture token streams"

      code, _out, err = run_main(["--language", "demo", "--root", root, "--check", "--require-receipt"])
      assert_equal 0, code, "engine-built corpus passes --check: #{err}"
    end
  end

  def run
    @skipped = []
    tests = methods(false).select { |name| name.start_with?("test_") }
    failures = 0
    tests.each do |name|
      send(name)
      puts "ok - #{name}"
    rescue AssertionFailed => e
      failures += 1
      warn "FAIL - #{name}: #{e.message}"
    end
    @skipped.each { |note| puts "skip - #{note}" }
    raise "test_onboard_language: #{failures} failure(s)" if failures.positive?
  end
end

TestOnboardLanguage.run if $PROGRAM_NAME == __FILE__
