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

require_relative "lib/language_closure"

module ReplayRuntimes
  # Batch workers: each runtime process is started once per language and
  # reads newline-delimited JSON requests {"input": "..."} from stdin,
  # writing one canonical token-stream JSON line per request.
  RUBY_SCRIPT = <<~'RB'
    require "json"
    require "semalume"
    emb_path = ARGV[2]
    emb = emb_path && !emb_path.empty? ? JSON.parse(File.read(emb_path)).map do |e|
      { "language" => e["language"], "grammar_json" => File.read(e["grammar"]),
        "classification_json" => File.read(e["classification"]) }
    end : []
    rt = Semalume::Runtime.new(grammar_json: File.read(ARGV[0]),
                               classification_json: File.read(ARGV[1]),
                               embedded: emb)
    $stdin.each_line do |line|
      request = JSON.parse(line)
      print rt.tokenize(request.fetch("input")).canonical_json, "\n"
      $stdout.flush
    end
  RB
  PYTHON_SCRIPT = <<~'PY'
    import json, sys
    import semalume_py
    g = open(sys.argv[1]).read(); c = open(sys.argv[2]).read()
    embedded = None
    if len(sys.argv) > 3 and sys.argv[3]:
        embedded = json.dumps([
            {"language": e["language"], "grammar_json": open(e["grammar"]).read(),
             "classification_json": open(e["classification"]).read()}
            for e in json.load(open(sys.argv[3]))
        ])
    rt = semalume_py.Runtime(g, c, None, embedded)
    for line in sys.stdin:
        request = json.loads(line)
        sys.stdout.write(rt.tokenize(request["input"]).canonical_json + "\n")
        sys.stdout.flush()
  PY
  TS_SCRIPT = <<~'JS'
    const fs = require("fs");
    const readline = require("readline");
    const { Runtime } = require(process.argv[1] + "/index.js");
    const g = fs.readFileSync(process.argv[2], "utf8");
    const c = fs.readFileSync(process.argv[3], "utf8");
    const embeddedPath = process.argv[4];
    const embedded = embeddedPath ? JSON.parse(fs.readFileSync(embeddedPath, "utf8")).map((e) => ({
      language: e.language,
      grammarJson: fs.readFileSync(e.grammar, "utf8"),
      classificationJson: fs.readFileSync(e.classification, "utf8"),
    })) : [];
    const rt = new Runtime(g, c, undefined, embedded);
    const rl = readline.createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const request = JSON.parse(line);
      process.stdout.write(rt.tokenize(request.input).canonicalJson + "\n");
    });
  JS

  # One long-lived child per batch-capable runtime (Ruby/Python/TS) per
  # language, avoiding a process spawn per corpus case.
  class RuntimeSession
    def initialize(command, env = {}, label: nil)
      @label = label || command.first
      @stdin, @stdout, @stderr, @wait = Open3.popen3(env, *command)
      @stderr_thread = Thread.new { @stderr.read }
    end

    def tokenize(input)
      @stdin.puts(JSON.generate({ "input" => input }))
      @stdin.flush
      line = @stdout.gets
      return JSON.parse(line) if line

      status = @wait.value
      detail = @stderr_thread.value.to_s.strip.lines.last.to_s.strip
      raise "#{@label} runtime exited (#{status.exitstatus}): #{detail}"
    end

    def close
      @stdin.close unless @stdin.closed?
      @stdout.close unless @stdout.closed?
      @stderr_thread.join(2)
      @wait.value
    end
  end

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

  # Dependency closure of embedded/delegate languages for a compiled semantics
  # package: [{ "language" => ..., "grammar" => path, "classification" => path }].
  # Fail-closed: a dependency without compiled artifacts is a hard error.
  def embedded_closure(build_dir, language)
    loader = lambda do |id|
      classification_path = File.join(build_dir, id, "#{id}.smls.json")
      grammar_path = File.join(build_dir, id, "#{id}.parg.json")
      raise "missing compiled artifacts for #{id}: #{grammar_path}, #{classification_path}" unless
        File.file?(classification_path) && File.file?(grammar_path)

      [JSON.parse(File.read(classification_path)), grammar_path, classification_path]
    end
    LanguageClosure.compiled_closure(language, lambda do |id|
      dep_artifact, _grammar, _classification = loader.call(id)
      dep_artifact
    end).filter_map do |id|
      next if id == language

      _artifact, grammar, classification = loader.call(id)
      { "language" => id, "grammar" => grammar, "classification" => classification }
    end
  end

  def rust_tokens(options, grammar, classification, input)
    Tempfile.create(["semalume-replay", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      JSON.parse(run([options[:semalume_rs], "tokenize", "--grammar", grammar,
                      "--classification", classification, "--input", file.path]))
    end
  end

  def open_sessions(options, grammar, classification, embedded_path)
    {
      ruby: RuntimeSession.new(
        ["ruby", "-I#{options[:ruby_root]}/lib", "-e", RUBY_SCRIPT, grammar, classification,
         embedded_path || ""], {}, label: "ruby"
      ),
      python: RuntimeSession.new(
        ["python3", "-u", "-c", PYTHON_SCRIPT, grammar, classification, embedded_path || ""],
        { "PYTHONPATH" => options[:python_root] }, label: "python"
      ),
      typescript: RuntimeSession.new(
        ["node", "-e", TS_SCRIPT, options[:ts_root], grammar, classification, embedded_path || ""],
        {}, label: "typescript"
      ),
    }
  end

  def main(argv)
    options = {
      languages_dir: File.expand_path("../languages", __dir__),
      build_dir: File.expand_path("../../build/artifacts/languages", __dir__),
      semalume_rs: File.expand_path("../../semalume-rs/target/debug/semalume-rs", __dir__),
      ruby_root: File.expand_path("../../semalume-ruby", __dir__),
      python_root: File.expand_path("../../semalume-py", __dir__),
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

      sessions = open_sessions(options, grammar, classification, embedded_file&.path)
      begin
        corpus["cases"].each do |test_case|
          expected = canonical_json(test_case["tokens"])
          actual_by_runtime = {}
          runtimes.each do |runtime|
            begin
              parsed = if runtime == :rust
                         rust_tokens(options, grammar, classification, test_case["input"])
                       else
                         sessions.fetch(runtime).tokenize(test_case["input"])
                       end
              actual_by_runtime[runtime] = canonical_json(parsed["tokens"])
            rescue StandardError => e
              failures << "#{language}/#{test_case['name']}/#{runtime}: #{e.message.lines.first&.strip}"
              actual_by_runtime[runtime] = "ERROR: #{e.message}"
            end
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
      ensure
        sessions.each_value do |session|
          session.close
        rescue StandardError
          nil
        end
        embedded_file&.unlink
      end
      language_receipt["ok"] = language_receipt["cases"].values.all? { |entry| entry["match"] }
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
