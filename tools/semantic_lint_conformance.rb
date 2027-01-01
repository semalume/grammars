#!/usr/bin/env ruby
# frozen_string_literal: true

# Semantic-lint conformance suite for a declarative `.smll` profile.
#
# Static checks: compile languages/<id>/<id>.smll, verify the compiled
# artifact checksum/language/rules/catalogue and the manifest source hash.
# Runtime checks: run the fixture documents in
# languages/<id>/corpus/semantic-cases.json through the semalume-rs CLI
# (`lint`), the LSP adapter (push + pull diagnostics), and SMP
# (`smp/open` + `smp/diagnostics`) and assert the documented rule codes.
#
#   ruby tools/semantic_lint_conformance.rb \
#     --bin ../semalume-rs/target/release/semalume-rs \
#     --receipt ../grammars/receipts/semantic-lint-conformance.json

require "digest"
require "json"
require "open3"
require "optparse"
require "tmpdir"
require_relative "compile_semantic_lint"
require_relative "lib/canonical_json"

module SemanticLintConformance
  module_function

  def sha256(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def codes(list)
    list.map { |item| [item["code"], item["severity"]] }.sort_by { |code, severity| [code.to_s, severity.to_s] }
  end

  def compare_codes(actual, expected)
    codes(actual) == codes(expected)
  end

  def validate_artifact_static(artifact, source_text, manifest, language)
    errors = []
    errors << "kind mismatch" unless artifact["kind"] == "semalume.semantic-lint"
    errors << "schema_version mismatch" unless artifact["schema_version"] == "1.0.0"
    errors << "language mismatch" unless artifact["language"] == language
    errors << "checksum mismatch" unless artifact["checksum"] == Semalume::CanonicalJSON.checksum(artifact)
    source = artifact["source"] || {}
    errors << "source file mismatch" unless source["file"] == "#{language}.smll"
    errors << "source hash mismatch" unless source["hash"] == sha256(source_text)
    manifest_source = manifest.dig("artifacts", "semantic_lint", "source_hash")
    errors << "manifest semantic_lint source hash is stale" unless manifest_source == sha256(source_text)

    rules = artifact["rules"] || []
    errors << "no rules" if rules.empty?
    codes = {}
    rule_keys = %w[
      code severity title message description kind declarations references nodes edges labels
      selectors scope normalize allow pattern relation
    ]
    selector_keys = %w[capture path role kind exclude_paths]
    rules.each do |rule|
      code = rule["code"].to_s
      errors << "rule missing code" if code.empty?
      errors << "duplicate rule code #{code}" if codes.key?(code)
      codes[code] = true
      unknown = rule.keys - rule_keys
      errors << "rule #{code}: unknown keys #{unknown.join(', ')}" unless unknown.empty?
      errors << "rule #{code}: bad severity" unless %w[error warning info].include?(rule["severity"])
      errors << "rule #{code}: bad kind" unless SemanticLintCompiler::KINDS.include?(rule["kind"])
      SemanticLintCompiler::REQUIRED_COLLECTIONS.fetch(rule["kind"], []).each do |collection|
        errors << "rule #{code}: missing #{collection}" unless rule[collection].is_a?(Array) && rule[collection].any?
      end
      %w[declarations references nodes edges labels selectors scope].each do |collection|
        next unless rule.key?(collection)

        unless rule[collection].is_a?(Array) && rule[collection].any?
          errors << "rule #{code}: #{collection} must be a non-empty array"
          next
        end
        rule[collection].each do |selector|
          unknown_keys = selector.keys - selector_keys
          errors << "rule #{code}: selector unknown keys #{unknown_keys.join(', ')}" unless unknown_keys.empty?
          unless %w[capture path role kind].any? { |key| selector.key?(key) }
            errors << "rule #{code}: selector needs capture/path/role/kind"
          end
        end
      end
    end

    implemented = (artifact["catalogue"] || []).select { |entry| entry["status"] == "implemented" }
    planned = (artifact["catalogue"] || []).select { |entry| entry["status"] == "planned" }
    implemented.each do |entry|
      errors << "catalogue implemented #{entry['code']} has no rule" unless codes.key?(entry["code"])
    end
    (codes.keys - implemented.map { |entry| entry["code"] }).each do |missing|
      errors << "rule #{missing} missing implemented catalogue entry"
    end
    planned.each do |entry|
      errors << "catalogue planned #{entry['code']} is implemented" if codes.key?(entry["code"])
    end
    errors << "catalogue has invalid status" unless (implemented.length + planned.length) == (artifact["catalogue"] || []).length
    errors
  end

  class LspClient
    def initialize(bin, args)
      @stdin, @stdout, @stderr, @wait = Open3.popen3(bin, "lsp", *args)
      @notifications = []
      @next_id = 0
      @buffer = +""
    end

    def send_message(message)
      body = JSON.generate(message)
      @stdin.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
      @stdin.flush
    end

    def read_message
      length = nil
      while (line = @stdout.gets)
        stripped = line.chomp
        break if stripped.empty?

        length = stripped.split(":", 2)[1].to_i if stripped.start_with?("Content-Length:")
      end
      return nil if length.nil?

      JSON.parse(@stdout.read(length))
    end

    def notify(method, params)
      send_message({ "jsonrpc" => "2.0", "method" => method, "params" => params })
    end

    def request(method, params)
      @next_id += 1
      id = @next_id
      send_message({ "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params })
      loop do
        message = read_message
        raise "LSP server closed" if message.nil?

        if message.key?("id")
          next unless message["id"] == id

          raise "LSP error: #{message['error']}" if message["error"]

          return message["result"]
        end
        @notifications << message
      end
    end

    def wait_notification(method, &predicate)
      loop do
        index = @notifications.index do |message|
          message["method"] == method && (predicate.nil? || predicate.call(message))
        end
        if index
          return @notifications.delete_at(index)
        end
        message = read_message
        raise "LSP server closed" if message.nil?

        next if message.key?("id")

        if message["method"] == method && (predicate.nil? || predicate.call(message))
          return message
        end
        @notifications << message
      end
    end

    def close
      @stdin.close unless @stdin.closed?
      @stdout.close unless @stdout.closed?
      @wait.value
    end
  end

  class SmpClient
    def initialize(bin, args)
      @stdin, @stdout, @stderr, @wait = Open3.popen3(bin, "smp", *args)
      @next_id = 0
    end

    def request(method, params)
      @next_id += 1
      id = @next_id
      @stdin.puts(JSON.generate({
        "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params,
      }))
      @stdin.flush
      loop do
        line = @stdout.gets
        raise "SMP server closed" if line.nil?

        message = JSON.parse(line)
        next unless message["id"] == id

        raise "SMP error: #{message['error']}" if message["error"]

        return message["result"]
      end
    end

    def close
      @stdin.close unless @stdin.closed?
      @stdout.close unless @stdout.closed?
      @wait.value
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
      parser.on("--all", "run every languages/<id>/<id>.smll profile and write an aggregate receipt") { options[:all] = true }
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
      options[:language_dir] ||= File.join(options[:languages_dir], "express")
      run_single(options)
    end
  end

  def run_profile(options, language_dir)
    results = []
    expect = lambda do |name, condition, detail = nil|
      results << { "name" => name, "passed" => condition ? true : false }
      warn "FAIL: #{name}#{detail ? " — #{detail}" : ''}" unless condition
    end

    language = File.basename(language_dir.chomp("/"))
    source_path = File.join(language_dir, "#{language}.smll")
    manifest_path = File.join(language_dir, "manifest.json")
    cases_path = File.join(language_dir, "corpus", "semantic-cases.json")
    source_text = File.read(source_path)
    manifest = JSON.parse(File.read(manifest_path))
    cases = JSON.parse(File.read(cases_path))

    artifact = SemanticLintCompiler.compile(source_text, source_path: source_path)
    static_errors = validate_artifact_static(artifact, source_text, manifest, language)
    extension = Array(manifest["filenames"]).first.to_s.sub(/\A\*/, "")
    extension = ".txt" if extension.empty?
    expect.call("compiled profile passes static validation", static_errors.empty?, static_errors.join("; "))
    expect.call("fixture cases reference #{language} profile", cases["language"] == language && cases["kind"] == "semalume.semantic-lint-cases")
    expect.call("fixture cases include clean and error families",
                cases["cases"].any? { |c| Array(c["tags"]).include?("clean") && Array(c["expect"]).empty? } &&
                  cases["cases"].any? { |c| !Array(c["expect"]).empty? })

    return results if options[:static_only] || static_errors.any?

    bin = options[:bin]
    unless File.executable?(bin)
      expect.call("semalume-rs binary available", false, "#{bin} is not executable")
      return results
    end

    Dir.mktmpdir("semalume-lint") do |dir|
      lint_path = File.join(dir, "#{language}.smll.json")
      File.write(lint_path, Semalume::CanonicalJSON.pretty(artifact))
      grammar = File.join(options[:build_dir], language, "#{language}.parg.json")
      classification = File.join(options[:build_dir], language, "#{language}.smls.json")
      expect.call("compiled grammar and semantics present", File.file?(grammar) && File.file?(classification), "#{grammar} / #{classification}")
      return results unless File.file?(grammar) && File.file?(classification)

      # --- CLI (`semalume-rs lint`) ---
      cases["cases"].each_with_index do |test_case, index|
        input_path = File.join(dir, "case-#{index}#{extension}")
        File.write(input_path, test_case["input"])
        stdout, stderr, status = Open3.capture3(
          bin, "lint",
          "--grammar", grammar, "--classification", classification,
          "--lint", lint_path, "--input", input_path
        )
        ok = status.success?
        payload = ok ? JSON.parse(stdout) : {}
        diagnostics = payload["diagnostics"] || []
        shape_ok = diagnostics.all? do |diagnostic|
          %w[code severity message rule offset start endOffset end].all? { |key| diagnostic.key?(key) } &&
            diagnostic["rule"] == diagnostic["code"] &&
            diagnostic["start"] == diagnostic["offset"] &&
            diagnostic["end"] == diagnostic["endOffset"] &&
            diagnostic["endOffset"].to_i > diagnostic["offset"].to_i &&
            !diagnostic["message"].to_s.empty?
        end
        expect.call("cli #{test_case['name']} diagnostics", ok && shape_ok && compare_codes(diagnostics, test_case["expect"]),
                    (ok ? diagnostics.map { |d| [d['code'], d['severity']] }.inspect : stderr))
      end

      # --- LSP (push + pull diagnostics) ---
      lsp = LspClient.new(bin, ["--grammar", grammar, "--classification", classification, "--lint", lint_path])
      lsp.request("initialize", { capabilities: { general: { positionEncodings: ["utf-16"] } } })
      lsp.notify("initialized", {})
      cases["cases"].each_with_index do |test_case, index|
        uri = "file:///case-#{index}#{extension}"
        lsp.notify("textDocument/didOpen", {
          "textDocument" => {
            "uri" => uri, "languageId" => language, "version" => 1, "text" => test_case["input"],
          }
        })
        push = lsp.wait_notification("textDocument/publishDiagnostics") do |message|
          message.dig("params", "uri") == uri
        end
        push_diagnostics = push.dig("params", "diagnostics") || []
        severity_map = { 1 => "error", 2 => "warning", 3 => "info" }
        push_items = push_diagnostics.map do |item|
          { "code" => item["code"], "severity" => severity_map[item["severity"]] }
        end
        lsp_shape = push_diagnostics.all? do |item|
          range = item["range"] || {}
          item["source"] == "semalume" &&
            range.dig("start", "line").is_a?(Integer) &&
            range.dig("end", "line").is_a?(Integer) &&
            item.dig("data", "rule") == item["code"]
        end
        expect.call("lsp push #{test_case['name']}", lsp_shape && compare_codes(push_items, test_case["expect"]),
                    push_diagnostics.inspect)

        pulled = lsp.request("textDocument/diagnostic", { "textDocument" => { "uri" => uri } })
        pull_items = (pulled["items"] || []).map do |item|
          { "code" => item["code"], "severity" => severity_map[item["severity"]] }
        end
        expect.call("lsp pull #{test_case['name']}", compare_codes(pull_items, test_case["expect"]), pulled.inspect)
      end
      lsp.close

      # --- SMP (`smp/open` + `smp/diagnostics`) ---
      smp = SmpClient.new(bin, ["--grammar", grammar, "--classification", classification, "--lint", lint_path])
      init = smp.request("smp/initialize", {})
      expect.call("smp semanticLint capability advertised", init.dig("capabilities", "semanticLint") == true)
      cases["cases"].each_with_index do |test_case, index|
        uri = "file:///case-#{index}#{extension}"
        opened = smp.request("smp/open", { "uri" => uri, "text" => test_case["input"], "version" => 1 })
        opened_diagnostics = opened["diagnostics"] || []
        smp_shape = opened_diagnostics.all? do |diagnostic|
          diagnostic["rule"] == diagnostic["code"] &&
            diagnostic["start"] == diagnostic["offset"] &&
            diagnostic["end"] == diagnostic["endOffset"] &&
            !diagnostic["message"].to_s.empty?
        end
        expect.call("smp open #{test_case['name']}", smp_shape && compare_codes(opened_diagnostics, test_case["expect"]),
                    opened_diagnostics.inspect)
        fetched = smp.request("smp/diagnostics", { "uri" => uri })
        expect.call("smp/diagnostics #{test_case['name']}", compare_codes(fetched["diagnostics"] || [], test_case["expect"]),
                    fetched.inspect)
      end
      model = smp.request("smp/model", {})
      expect.call("smp model graph reports semantic lint profile",
                  model.dig("semanticLint", "language") == language &&
                    model.dig("semanticLint", "rules").to_i == artifact["rules"].length)
      smp.close
    end

    results
  end

  def profile_receipt(language, results)
    failures = results.reject { |result| result["passed"] }.map { |result| result["name"] }
    {
      "language" => language,
      "profile" => "#{language}.smll",
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures,
      "results" => results
    }
  end

  def conformance_language_dirs(options)
    Dir.children(options[:languages_dir]).sort.filter_map do |id|
      dir = File.join(options[:languages_dir], id)
      next unless File.directory?(dir) && File.file?(File.join(dir, "#{id}.smll"))

      dir
    end
  end

  def run_single(options)
    language = File.basename(options[:language_dir].chomp("/"))
    entry = profile_receipt(language, run_profile(options, options[:language_dir]))
    receipt = {
      "kind" => "semalume.semantic-lint-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/semantic_lint_conformance.rb",
      "language" => language,
      "profile" => "#{language}.smll",
      "checks" => entry["checks"],
      "passed" => entry["passed"],
      "failures" => entry["failures"],
      "results" => entry["results"],
    }
    failures = entry["failures"]
    line = if failures.empty?
             "Semantic-lint conformance: #{entry['checks']} checks passed"
           else
             "Semantic-lint conformance failures: #{failures.join(', ')}"
           end
    emit_receipt(receipt, options, failures, line)
  end

  def run_all(options)
    dirs = conformance_language_dirs(options)
    raise "no semantic-lint profiles found under #{options[:languages_dir]}" if dirs.empty?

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
      "kind" => "semalume.semantic-lint-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/semantic_lint_conformance.rb",
      "profiles" => entries.length,
      "checks" => total_checks,
      "passed" => total_passed,
      "failures" => failures,
      "languages" => entries,
    }
    line = if failures.empty?
             "Semantic-lint conformance (#{entries.length} profiles): #{total_checks} checks passed"
           else
             "Semantic-lint conformance failures: #{failures.join(', ')}"
           end
    emit_receipt(receipt, options, failures, line)
  end

  def emit_receipt(receipt, options, failures, line)
    rendered = JSON.pretty_generate(receipt) + "\n"
    drift = false
    if options[:check]
      current = options[:receipt] && File.file?(options[:receipt]) ? File.read(options[:receipt]) : ""
      drift = current != rendered
      warn "semantic-lint conformance receipt drift: run ruby tools/semantic_lint_conformance.rb --all --receipt #{options[:receipt]}" if drift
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
end

SemanticLintConformance.main(ARGV) if $PROGRAM_NAME == __FILE__
