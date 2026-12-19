#!/usr/bin/env ruby
# frozen_string_literal: true

# Cross-runtime conformance replay: runs every corpus case through the Rust,
# Ruby/Magnus, Python/PyO3 and TypeScript/wasm runtimes and checks that each
# produces the corpus's canonical token stream byte-for-byte. Languages with
# embedded-language declarations pass the dependency closure to every runtime.

require "json"
require "open3"
require "optparse"
require "tempfile"

module ReplayRuntimes
  RUBY_SCRIPT = <<~'RB'
    require "json"
    require "semalume"
    emb = ARGV[3] ? JSON.parse(File.read(ARGV[3])).map do |e|
      { "language" => e["language"], "grammar_json" => File.read(e["grammar"]),
        "classification_json" => File.read(e["classification"]) }
    end : []
    rt = Semalume::Runtime.new(grammar_json: File.read(ARGV[0]),
                               classification_json: File.read(ARGV[1]),
                               embedded: emb)
    print rt.tokenize(File.read(ARGV[2])).canonical_json
  RB
  PYTHON_SCRIPT = <<~'PY'
    import json, sys
    import semalume_py
    g = open(sys.argv[1]).read(); c = open(sys.argv[2]).read()
    embedded = None
    if len(sys.argv) > 4 and sys.argv[4]:
        embedded = json.dumps([
            {"language": e["language"], "grammar_json": open(e["grammar"]).read(),
             "classification_json": open(e["classification"]).read()}
            for e in json.load(open(sys.argv[4]))
        ])
    rt = semalume_py.Runtime(g, c, None, embedded)
    print(rt.tokenize(open(sys.argv[3], newline="").read()).canonical_json, end="")
  PY
  TS_SCRIPT = <<~'JS'
    const fs = require("fs");
    const { Runtime } = require(process.argv[1] + "/index.js");
    const g = fs.readFileSync(process.argv[2], "utf8");
    const c = fs.readFileSync(process.argv[3], "utf8");
    const embedded = process.argv[4] ? JSON.parse(fs.readFileSync(process.argv[4], "utf8")).map((e) => ({
      language: e.language,
      grammarJson: fs.readFileSync(e.grammar, "utf8"),
      classificationJson: fs.readFileSync(e.classification, "utf8"),
    })) : [];
    const rt = new Runtime(g, c, undefined, embedded);
    process.stdout.write(rt.tokenize(fs.readFileSync(process.argv[5], "utf8")).canonicalJson);
  JS

  module_function

  def canonicalize(object)
    case object
    when Hash
      object.keys.sort.each_with_object({}) { |key, out| out[key] = canonicalize(object[key]) }
    when Array
      object.map { |value| canonicalize(value) }
    else
      object
    end
  end

  def canonical_json(object)
    JSON.generate(canonicalize(object))
  end

  def run(command, env = {})
    stdout, stderr, status = Open3.capture3(env, *command)
    raise "command failed (#{status.exitstatus}): #{command.first(3).join(' ')}\n#{stderr}" unless status.success?

    stdout
  end

  # Language ids this compiled semantics package depends on for tokenization:
  # embedded languages plus delegate/literate composition references.
  def dependency_language_ids(artifact)
    ids = Array(artifact["embedded"]).filter_map { |embed| embed.is_a?(Hash) ? embed["language"] : nil }
    delegate = artifact["delegate"]
    if delegate.is_a?(Hash)
      refs = case delegate["kind"]
             when "delegating" then [delegate["root"], delegate["language"]]
             when "literate" then [delegate["base"], delegate["tex"]]
             else []
             end
      refs.each do |ref|
        ids << ref["language"] if ref.is_a?(Hash) && ref["language"].is_a?(String)
      end
    end
    ids.reject { |id| id.nil? || id.empty? }
  end

  # Dependency closure of embedded/delegate languages for a compiled semantics
  # package: [{ "language" => ..., "grammar" => path, "classification" => path }]
  def embedded_closure(build_dir, language, visited = {})
    return [] if visited[language]

    visited[language] = true
    classification_path = File.join(build_dir, language, "#{language}.smls.json")
    return [] unless File.file?(classification_path)

    artifact = JSON.parse(File.read(classification_path))
    out = []
    dependency_language_ids(artifact).each do |nested|
      next if nested.nil? || nested.empty? || visited[nested]

      nested_grammar = File.join(build_dir, nested, "#{nested}.parg.json")
      nested_classification = File.join(build_dir, nested, "#{nested}.smls.json")
      next unless File.file?(nested_grammar) && File.file?(nested_classification)

      out << { "language" => nested, "grammar" => nested_grammar, "classification" => nested_classification }
      out.concat(embedded_closure(build_dir, nested, visited))
    end
    out
  end

  def tokens_for(runtime, options, grammar, classification, input_path, embedded_path = nil)
    case runtime
    when :rust
      JSON.parse(run([options[:semalume_rs], "tokenize", "--grammar", grammar,
                      "--classification", classification, "--input", input_path]))
    when :ruby
      args = ["ruby", "-I#{options[:ruby_root]}/lib", "-e", RUBY_SCRIPT, grammar, classification, input_path]
      args << embedded_path if embedded_path
      JSON.parse(run(args))
    when :python
      args = ["python3", "-c", PYTHON_SCRIPT, grammar, classification, input_path]
      args << embedded_path if embedded_path
      JSON.parse(run(args, { "PYTHONPATH" => options[:python_root] }))
    when :typescript
      args = ["node", "-e", TS_SCRIPT, options[:ts_root], grammar, classification]
      args << (embedded_path || "")
      args << input_path
      JSON.parse(run(args))
    end
  end

  def main(argv)
    options = {
      languages_dir: File.expand_path("../languages", __dir__),
      build_dir: File.expand_path("../../build/artifacts/languages", __dir__),
      semalume_rs: File.expand_path("../../semalume-rs/target/debug/semalume-rs", __dir__),
      ruby_root: File.expand_path("../../semalume-ruby", __dir__),
      python_root: File.expand_path("../../semalume-python", __dir__),
      ts_root: File.expand_path("../../semalume-ts", __dir__),
      receipt: nil,
    }
    OptionParser.new do |parser|
      parser.on("--languages-dir DIR") { |value| options[:languages_dir] = value }
      parser.on("--build-dir DIR") { |value| options[:build_dir] = value }
      parser.on("--semalume-rs PATH") { |value| options[:semalume_rs] = value }
      parser.on("--ruby-root DIR") { |value| options[:ruby_root] = value }
      parser.on("--python-root DIR") { |value| options[:python_root] = value }
      parser.on("--ts-root DIR") { |value| options[:ts_root] = value }
      parser.on("--language LANG") { |value| options[:languages] = value.split(",") }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
    end.parse!(argv)

    languages = options[:languages] || Dir.children(options[:languages_dir]).sort.select do |entry|
      File.file?(File.join(options[:languages_dir], entry, "corpus", "corpus.json"))
    end
    runtimes = %i[rust ruby python typescript]
    failures = []
    receipt = { "kind" => "semalume.runtime-replay-receipt", "schema_version" => "1.0.0",
                "runtimes" => runtimes.map(&:to_s), "languages" => {} }

    languages.each do |language|
      dir = File.join(options[:languages_dir], language)
      corpus_path = File.join(dir, "corpus", "corpus.json")
      grammar = File.join(options[:build_dir], language, "#{language}.parg.json")
      classification = File.join(options[:build_dir], language, "#{language}.smls.json")
      corpus = JSON.parse(File.read(corpus_path))
      embedded = embedded_closure(options[:build_dir], language)
      embedded_file = nil
      unless embedded.empty?
        embedded_file = Tempfile.new(["semalume-embedded", ".json"])
        embedded_file.write(JSON.generate(embedded))
        embedded_file.close
      end
      language_receipt = { "cases" => {}, "embedded" => embedded.map { |entry| entry["language"] } }
      receipt["languages"][language] = language_receipt

      corpus["cases"].each do |test_case|
        expected = canonical_json(test_case["tokens"])
        actual_by_runtime = {}
        runtimes.each do |runtime|
          Tempfile.create(["semalume-replay", ".txt"]) do |file|
            file.binmode
            file.write(test_case["input"])
            file.flush
            parsed = tokens_for(runtime, options, grammar, classification, file.path,
                                embedded_file&.path)
            actual_by_runtime[runtime] = canonical_json(parsed["tokens"])
          end
        rescue StandardError => e
          failures << "#{language}/#{test_case['name']}/#{runtime}: #{e.message.lines.first&.strip}"
          actual_by_runtime[runtime] = "ERROR: #{e.message}"
        end
        differing = actual_by_runtime.reject { |_runtime, value| value == expected }
        language_receipt["cases"][test_case["name"]] = {
          "match" => differing.empty?,
          "mismatched_runtimes" => differing.keys,
        }
        differing.each do |runtime, value|
          failures << "#{language}/#{test_case['name']}/#{runtime}: token stream diverges (#{value[0, 120]})"
        end
      end
      embedded_file&.unlink
    end

    if options[:receipt]
      File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
    end
    if failures.empty?
      puts "all runtimes replay #{languages.size} language(s) byte-identically"
      exit 0
    else
      failures.each { |failure| warn failure }
      puts "#{failures.size} runtime mismatches"
      exit 1
    end
  end
end

ReplayRuntimes.main(ARGV) if $PROGRAM_NAME == __FILE__
