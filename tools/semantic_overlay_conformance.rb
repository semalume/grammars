#!/usr/bin/env ruby
# frozen_string_literal: true

# Navigation conformance suite for declarative `.smlo` semantic overlays.
#
# Static checks: compile languages/<id>/<id>.smlo from its JSON source against
# the language package checksums, verify the sealed artifact envelope/checksum
# and pairing, the manifest source hash, and the navigation fixture contract
# (languages/<id>/corpus/navigation-cases.json).
# Runtime checks: build artifacts in a build tree carry the compiled
# `<id>.smlo.json` sibling beside `<id>.smls.json`; the SMP server picks it up
# by auto-discovery (no --overlay flag) and advertises `semanticOverlay`, then
# workspace symbols, definition, references, and rename are exercised for each
# fixture case over both SMP (`smp/*`) and LSP (`textDocument/*`,
# `workspace/symbol`).
#
#   ruby tools/semantic_overlay_conformance.rb --all \
#     --bin ../semalume-rs/target/release/semalume-rs \
#     --build-dir ../build/artifacts/languages \
#     --receipt receipts/navigation-conformance.json

require "json"
require "open3"
require "optparse"
require_relative "compile_semantic_overlay"
require_relative "lib/canonical_json"
require_relative "lib/protocol_conformance"

module SemanticOverlayConformance
  SHA256 = /\Asha256:[0-9a-f]{64}\z/.freeze
  POSITION_ENCODING = "utf-16"

  module_function

  def sha256(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def canonical(object)
    Semalume::CanonicalJSON.generate(object)
  end

  def lsp_offset(positioned, range)
    positioned.offset(range.dig("start", "line"), range.dig("start", "character"), POSITION_ENCODING)
  end

  def position_for(positioned, offset)
    positioned.position(offset, POSITION_ENCODING)
  end

  def result_of(client, method, params)
    response = client.request(method, params)
    raise ProtocolConformance::ProtocolError, "#{method} failed: #{response.inspect[0, 400]}" if response.key?("error")

    response["result"]
  end

  def validate_overlay_static(source_path, manifest, language, manifest_source_hash)
    errors = []
    source = SemanticOverlayCompiler.load_source(source_path)
    errors << "overlay source has no overlay payload" unless source["overlay"].is_a?(Hash)
    manifest_overlay = manifest.dig("artifacts", "semantic_overlay")
    if manifest_overlay
      # Manifest claim validation is performed by tools/capability_matrix.rb;
      # here only the source envelope and payload shape are checked.
      errors << "manifest artifacts.semantic_overlay.path must be #{language}.smlo" unless manifest_overlay["path"] == "#{language}.smlo"
      declared = manifest_overlay["source_hash"].to_s
      errors << "manifest artifacts.semantic_overlay.source_hash is stale" unless declared == manifest_source_hash
    end
    errors
  rescue SemanticOverlayCompiler::Error => e
    ["overlay source invalid: #{e.message}"]
  end

  def validate_compiled_overlay(build_dir, source_path, language)
    package_path = File.join(build_dir, language, "#{language}.package.json")
    compile_path = File.join(build_dir, language, "#{language}.smlo.json")
    errors = []
    unless File.file?(package_path)
      return ["compiled language package missing: #{package_path}"]
    end
    unless File.file?(compile_path)
      return ["compiled overlay artifact missing: #{compile_path}"]
    end

    expected = SemanticOverlayCompiler.compile(source_path: source_path, package_path: package_path)
    actual = JSON.parse(File.read(compile_path))
    errors << "compiled overlay kind mismatch" unless actual["kind"] == "semalume.semantic-overlay"
    errors << "compiled overlay schema mismatch" unless actual["schema_version"] == "1.0.0"
    errors << "compiled overlay language mismatch" unless actual["language"] == language
    errors << "compiled overlay checksum mismatch" unless actual["checksum"] == Semalume::CanonicalJSON.checksum(actual)
    errors << "compiled overlay checksum is stale" unless actual["checksum"] == expected["checksum"]
    errors << "compiled overlay artifact differs from source" unless canonical(actual) == canonical(expected)
    package = JSON.parse(File.read(package_path))
    grammar_checksum = package.dig("artifacts", "grammar", "checksum")
    semantics_checksum = package.dig("artifacts", "semantics", "checksum")
    errors << "compiled overlay grammar_checksum not paired with package" unless actual["grammar_checksum"] == grammar_checksum
    errors << "compiled overlay semantics_checksum not paired with package" unless actual["semantics_checksum"] == semantics_checksum
    errors
  rescue SemanticOverlayCompiler::Error, JSON::ParserError => e
    ["compiled overlay invalid: #{e.message}"]
  end

  def validate_cases(cases, language)
    errors = []
    errors << "fixture kind mismatch" unless cases["kind"] == "semalume.navigation-cases"
    errors << "fixture schema mismatch" unless cases["schema_version"] == "1.0.0"
    errors << "fixture language mismatch" unless cases["language"] == language
    errors << "fixture overlay mismatch" unless cases["overlay"] == "#{language}.smlo"
    list = cases["cases"]
    unless list.is_a?(Array) && !list.empty?
      errors << "fixture cases empty"
      return errors
    end
    seen = {}
    list.each do |test_case|
      name = test_case["name"].to_s
      errors << "fixture case missing name" if name.empty?
      errors << "duplicate fixture case #{name}" if seen.key?(name)
      seen[name] = true
      input = test_case["input"]
      unless input.is_a?(String) && !input.empty?
        errors << "fixture case #{name}: missing input"
        next
      end
      symbol = test_case["symbol"].to_s
      errors << "fixture case #{name}: missing symbol" if symbol.empty?
      kind = test_case["kind"].to_s
      errors << "fixture case #{name}: missing kind" if kind.empty?
      definition_offset = test_case["definition_offset"]
      unless definition_offset.is_a?(Integer) && definition_offset >= 0
        errors << "fixture case #{name}: bad definition_offset"
        next
      end
      errors << "fixture case #{name}: definition_offset not on symbol" unless input.byteslice(definition_offset, symbol.bytesize) == symbol
      expected = test_case["expected_offsets"]
      unless expected.is_a?(Array) && !expected.empty? && expected.all? { |v| v.is_a?(Integer) && v >= 0 }
        errors << "fixture case #{name}: bad expected_offsets"
        next
      end
      errors << "fixture case #{name}: expected_offsets missing definition" unless expected.include?(definition_offset)
      expected.each do |offset|
        errors << "fixture case #{name}: expected offset #{offset} not on symbol" unless input.byteslice(offset, symbol.bytesize) == symbol
      end
      if test_case.key?("reference_offset")
        ref = test_case["reference_offset"]
        unless ref.is_a?(Integer) && ref >= 0 && expected.include?(ref)
          errors << "fixture case #{name}: reference_offset not in expected_offsets"
        end
      end
      errors << "fixture case #{name}: missing rename_new_name" if test_case["rename_new_name"].to_s.empty?
    end
    errors
  end

  def navigation_family_valid?(cases)
    list = cases["cases"]
    list.is_a?(Array) && !list.empty? && list.all? do |test_case|
      test_case["definition_offset"].is_a?(Integer) &&
        test_case["expected_offsets"].is_a?(Array) &&
        test_case["expected_offsets"].include?(test_case["definition_offset"])
    end
  end

  class Recorder
    attr_reader :results

    def initialize
      @results = []
    end

    def expect(name, condition, detail = nil)
      @results << { "name" => name, "passed" => condition ? true : false }
      warn "FAIL: #{name}#{detail ? " — #{detail}" : ''}" unless condition
    end
  end

  def runtime_checks(recorder, options, language, cases, extension)
    bin = options[:bin]
    unless File.executable?(bin)
      recorder.expect("semalume-rs binary available", false, "#{bin} is not executable")
      return
    end

    grammar = File.join(options[:build_dir], language, "#{language}.parg.json")
    classification = File.join(options[:build_dir], language, "#{language}.smls.json")
    unless File.file?(grammar) && File.file?(classification)
      recorder.expect("compiled grammar and semantics present", false, "#{grammar} / #{classification}")
      return
    end

    smp_args = [
      "--grammar", grammar,
      "--classification", classification,
      "--language", language,
    ]
    smp = ProtocolConformance::SmpClient.new(bin, smp_args)
    begin
      init = result_of(smp, "smp/initialize", {})
      recorder.expect("smp semanticOverlay capability advertised", init.dig("capabilities", "semanticOverlay") == true,
                      init.dig("capabilities", "semanticOverlay").inspect)

      lsp_client = ProtocolConformance::LspClient.new(bin, grammar, classification, nil, nil, language: language)
      begin
        lsp_init = lsp_client.request("initialize", {
          processId: nil, rootUri: nil,
          capabilities: { general: { positionEncodings: [POSITION_ENCODING] } },
        }, id: 1)
        lsp_client.notify("initialized", {})
        recorder.expect("lsp initialize serverInfo", lsp_init.dig("result", "serverInfo", "name") == "semalume-rs")

        cases["cases"].each_with_index do |test_case, index|
          name = test_case["name"]
          input = test_case["input"]
          symbol = test_case["symbol"]
          expected_kind = test_case["kind"]
          definition_offset = test_case["definition_offset"]
          reference_offset = test_case["reference_offset"]
          query_offset = reference_offset || definition_offset
          expected_offsets = test_case["expected_offsets"]
          rename_new_name = test_case["rename_new_name"]
          positioned = ProtocolConformance::PositionedText.new(input)
          uri = "file:///navigation-case-#{index}#{extension}"

          opened = result_of(smp, "smp/open", { "uri" => uri, "text" => input, "version" => 1 })
          recorder.expect("smp open #{name}", opened["tokens"].to_i.positive?, opened.inspect[0, 200])

          workspace = result_of(smp, "smp/workspaceSymbols", { "query" => "" })
          symbols = workspace["symbols"] || []
          definition_matches = symbols.any? do |item|
            item["name"] == symbol && item["kind"] == expected_kind && item["uri"] == uri &&
              lsp_offset(positioned, item["range"]) == definition_offset
          end
          recorder.expect("smp workspaceSymbols #{name}", definition_matches, symbols.inspect[0, 400])

          definition = result_of(smp, "smp/definition", { "uri" => uri, "offset" => query_offset })
          definition_offsets = (definition["locations"] || []).map { |loc| lsp_offset(positioned, loc["range"]) }
          recorder.expect("smp definition #{name}", definition_offsets.include?(definition_offset),
                          "queried #{query_offset}, got #{definition_offsets.inspect}")

          references = result_of(smp, "smp/references", {
            "uri" => uri, "offset" => definition_offset, "includeDeclaration" => true,
          })
          reference_offsets = (references["locations"] || []).map { |loc| lsp_offset(positioned, loc["range"]) }
          recorder.expect("smp references #{name}",
                          expected_offsets.all? { |offset| reference_offsets.include?(offset) } &&
                            reference_offsets.length >= expected_offsets.length,
                          "expected #{expected_offsets.inspect}, got #{reference_offsets.inspect}")

          rename = result_of(smp, "smp/rename", {
            "uri" => uri, "offset" => query_offset, "newName" => rename_new_name,
          })
          smp_edits = (rename["changes"] || {}).values.flatten
          smp_rename_offsets = smp_edits.map { |edit| lsp_offset(positioned, edit["range"]) }
          recorder.expect("smp rename #{name}",
                          smp_edits.all? { |edit| edit["newText"] == rename_new_name } &&
                            expected_offsets.all? { |offset| smp_rename_offsets.include?(offset) },
                          "expected #{expected_offsets.inspect}, got #{smp_rename_offsets.inspect}")

          lsp_client.notify("textDocument/didOpen", {
            textDocument: { uri: uri, languageId: language, version: 1, text: input },
          })
          query_position = position_for(positioned, query_offset)
          definition_position = position_for(positioned, definition_offset)

          document_symbols = lsp_client.request("textDocument/documentSymbol", { textDocument: { uri: uri } })
          doc_syms = document_symbols["result"]
          recorder.expect("lsp documentSymbol #{name}", doc_syms.is_a?(Array) && !doc_syms.empty?,
                          doc_syms.inspect[0, 300])

          lsp_workspace = lsp_client.request("workspace/symbol", { query: symbol })
          lsp_symbols = lsp_workspace["result"]
          recorder.expect("lsp workspace/symbol #{name}",
                          lsp_symbols.is_a?(Array) && lsp_symbols.any? { |item| item["name"] == symbol },
                          lsp_symbols.inspect[0, 300])

          lsp_definition = lsp_client.request("textDocument/definition", {
            textDocument: { uri: uri }, position: query_position,
          })
          lsp_definition_locs = Array(lsp_definition["result"])
          lsp_definition_offsets = lsp_definition_locs.map { |loc| lsp_offset(positioned, loc["range"]) }
          recorder.expect("lsp definition #{name}", lsp_definition_offsets.include?(definition_offset),
                          "queried #{query_offset}, got #{lsp_definition_offsets.inspect}")

          lsp_references = lsp_client.request("textDocument/references", {
            textDocument: { uri: uri }, position: definition_position,
            context: { includeDeclaration: true },
          })
          lsp_reference_locs = Array(lsp_references["result"])
          lsp_reference_offsets = lsp_reference_locs.map { |loc| lsp_offset(positioned, loc["range"]) }
          recorder.expect("lsp references #{name}",
                          expected_offsets.all? { |offset| lsp_reference_offsets.include?(offset) },
                          "expected #{expected_offsets.inspect}, got #{lsp_reference_offsets.inspect}")

          lsp_rename = lsp_client.request("textDocument/rename", {
            textDocument: { uri: uri }, position: query_position, newName: rename_new_name,
          })
          lsp_edits = (lsp_rename.dig("result", "changes", uri) || [])
          lsp_rename_offsets = lsp_edits.map { |edit| lsp_offset(positioned, edit["range"]) }
          recorder.expect("lsp rename #{name}",
                          lsp_edits.all? { |edit| edit["newText"] == rename_new_name } &&
                            expected_offsets.all? { |offset| lsp_rename_offsets.include?(offset) },
                          "expected #{expected_offsets.inspect}, got #{lsp_rename_offsets.inspect}")
        end
      ensure
        lsp_client.close
      end
    ensure
      smp.close
    end
  rescue ProtocolConformance::ProtocolError, StandardError => e
    recorder.expect("runtime navigation checks completed", false, e.message)
  end

  def run_profile(options, language_dir)
    recorder = Recorder.new
    language = File.basename(language_dir.chomp("/"))
    source_path = File.join(language_dir, "#{language}.smlo")
    manifest_path = File.join(language_dir, "manifest.json")
    cases_path = File.join(language_dir, "corpus", "navigation-cases.json")
    source_text = File.read(source_path)
    manifest = JSON.parse(File.read(manifest_path))
    cases = JSON.parse(File.read(cases_path))

    static_errors = validate_overlay_static(source_path, manifest, language, sha256(source_text))
    recorder.expect("compiled overlay passes static validation", static_errors.empty?, static_errors.join("; "))
    recorder.expect("fixture cases reference #{language} overlay",
                    cases["kind"] == "semalume.navigation-cases" &&
                      cases["language"] == language && cases["overlay"] == "#{language}.smlo")
    recorder.expect("fixture cases cover definition navigation", navigation_family_valid?(cases))
    case_errors = validate_cases(cases, language)
    recorder.expect("fixture cases pass navigation schema checks", case_errors.empty?, case_errors.join("; "))

    grammar = File.join(options[:build_dir], language, "#{language}.parg.json")
    classification = File.join(options[:build_dir], language, "#{language}.smls.json")
    recorder.expect("compiled grammar and semantics present",
                    File.file?(grammar) && File.file?(classification), "#{grammar} / #{classification}")

    overlay_errors = validate_compiled_overlay(options[:build_dir], source_path, language)
    recorder.expect("compiled overlay artifact matches source and package",
                    overlay_errors.empty?, overlay_errors.join("; "))

    return recorder.results if options[:static_only] || !static_errors.empty? || !case_errors.empty? || !overlay_errors.empty?

    extension = Array(manifest["filenames"]).first.to_s.sub(/\A\*/, "")
    extension = ".txt" if extension.empty?
    runtime_checks(recorder, options, language, cases, extension)
    recorder.results
  end

  def profile_receipt(language, results)
    failures = results.reject { |result| result["passed"] }.map { |result| result["name"] }
    {
      "language" => language,
      "overlay" => "#{language}.smlo",
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures,
      "results" => results,
    }
  end

  def conformance_language_dirs(options)
    Dir.children(options[:languages_dir]).sort.filter_map do |id|
      dir = File.join(options[:languages_dir], id)
      next unless File.directory?(dir) && File.file?(File.join(dir, "#{id}.smlo")) &&
                  File.file?(File.join(dir, "corpus", "navigation-cases.json"))

      dir
    end
  end

  def run_single(options)
    language = File.basename(options[:language_dir].chomp("/"))
    entry = profile_receipt(language, run_profile(options, options[:language_dir]))
    receipt = {
      "kind" => "semalume.navigation-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/semantic_overlay_conformance.rb",
      "language" => language,
      "overlay" => "#{language}.smlo",
      "checks" => entry["checks"],
      "passed" => entry["passed"],
      "failures" => entry["failures"],
      "results" => entry["results"],
    }
    failures = entry["failures"]
    line = if failures.empty?
             "Navigation conformance: #{entry['checks']} checks passed"
           else
             "Navigation conformance failures: #{failures.join(', ')}"
           end
    emit_receipt(receipt, options, failures, line)
  end

  def run_all(options)
    dirs = conformance_language_dirs(options)
    raise "no semantic-overlay navigation profiles found under #{options[:languages_dir]}" if dirs.empty?

    entries = dirs.map do |dir|
      language = File.basename(dir)
      profile_receipt(language, run_profile(options, dir))
    end
    total_checks = entries.sum { |entry| entry["checks"] }
    total_passed = entries.sum { |entry| entry["passed"] }
    failures = entries.flat_map do |entry|
      entry["failures"].map { |name| "#{entry['language']}: #{name}" }
    end
    receipt = {
      "kind" => "semalume.navigation-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/semantic_overlay_conformance.rb",
      "profiles" => entries.length,
      "checks" => total_checks,
      "passed" => total_passed,
      "failures" => failures,
      "languages" => entries,
    }
    line = if failures.empty?
             "Navigation conformance (#{entries.length} profiles): #{total_checks} checks passed"
           else
             "Navigation conformance failures: #{failures.join(', ')}"
           end
    emit_receipt(receipt, options, failures, line)
  end

  def emit_receipt(receipt, options, failures, line)
    rendered = JSON.pretty_generate(receipt) + "\n"
    drift = false
    if options[:check]
      current = options[:receipt] && File.file?(options[:receipt]) ? File.read(options[:receipt]) : ""
      drift = current != rendered
      warn "navigation conformance receipt drift: run ruby tools/semantic_overlay_conformance.rb --all --receipt #{options[:receipt]}" if drift
    elsif options[:receipt]
      File.write(options[:receipt], rendered)
    end
    if options[:report]
      File.write(options[:report], "#{line}\n")
    end
    if failures.empty? && !drift
      puts line
      exit 0
    else
      warn(line) unless failures.empty?
      exit 1
    end
  end

  def main(argv)
    options = {
      languages_dir: File.expand_path("../languages", __dir__),
      language_dir: nil,
      build_dir: ENV["SEMALUME_BUILD_DIR"] || File.expand_path("../../build/artifacts/languages", __dir__),
      bin: ENV["SEMALUME_RS"] || File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      static_only: false,
      all: false,
      check: false,
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--build-dir DIR") { |value| options[:build_dir] = value }
      parser.on("--language-dir DIR") { |value| options[:language_dir] = value }
      parser.on("--languages-dir DIR") { |value| options[:languages_dir] = value }
      parser.on("--all", "run every languages/<id>/<id>.smlo overlay with navigation fixtures") { options[:all] = true }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
      parser.on("--static-only") { options[:static_only] = true }
      parser.on("--check", "verify the committed receipt matches a fresh run") { options[:check] = true }
    end.parse!(argv)
    raise "--check requires --receipt PATH" if options[:check] && options[:receipt].nil?
    raise "--all cannot be combined with --language-dir" if options[:all] && options[:language_dir]

    if options[:all]
      run_all(options)
    else
      options[:language_dir] ||= File.join(options[:languages_dir], "json")
      run_single(options)
    end
  end
end

SemanticOverlayConformance.main(ARGV) if $PROGRAM_NAME == __FILE__
