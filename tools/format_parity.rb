#!/usr/bin/env ruby
# frozen_string_literal: true

# Cross-runtime formatting parity gate. Runs the shared language-independent
# formatting vectors (conformance/format-parity.json) through the Rust, Ruby,
# Python and TypeScript runtimes and requires byte-identical formatted output
# and edit lists (matching the fixture) from every runtime.

require "json"
require "open3"
require "optparse"
require "tempfile"

require_relative "lib/data_support"

module FormatParity
  ROOT = File.expand_path("..", __dir__)

  RUBY_SCRIPT = <<~'RB'
    require "json"
    native_mode = false
    begin
      require "semalume"
    rescue LoadError
      require "semalume/semalume_native"
      native_mode = true
    end
    native_runtime = lambda do |grammar, classification, language|
      begin
        SemalumeNative::Runtime.new(grammar, classification, language, nil, nil)
      rescue ArgumentError
        SemalumeNative::Runtime.new(grammar, classification, language, nil)
      end
    end
    cache = {}
    runtime_for = lambda do |req|
      cache[req["language"]] ||= begin
        grammar = File.read(req["grammar"])
        classification = File.read(req["classification"])
        if native_mode
          native_runtime.call(grammar, classification, req["language"])
        else
          begin
            Semalume::Runtime.new(grammar_json: grammar, classification_json: classification)
          rescue ArgumentError
            native_mode = true
            native_runtime.call(grammar, classification, req["language"])
          end
        end
      end
    end
    $stdin.each_line do |line|
      req = JSON.parse(line)
      begin
        runtime = runtime_for.call(req)
        model = File.read(req["model"])
        payload = if native_mode
                    runtime.format_json(req["input"], model, req["mode"], req["start"], req["end"],
                                        req["offset"], req["typed"], nil)
                  else
                    runtime.format_json(req["input"], model_json: model, mode: req["mode"],
                                        start: req["start"], range_end: req["end"],
                                        offset: req["offset"], typed: req["typed"])
                  end
        puts JSON.generate({ "ok" => true, "result" => JSON.parse(payload) })
      rescue StandardError => e
        puts JSON.generate({ "ok" => false, "error" => "#{e.class}: #{e.message}" })
      end
      $stdout.flush
    end
  RB

  PYTHON_SCRIPT = <<~'PY'
    import json
    import sys
    import semalume_py

    runtime = None
    language = None
    for line in sys.stdin:
        req = json.loads(line)
        try:
            if req["language"] != language:
                with open(req["grammar"], encoding="utf-8") as handle:
                    grammar = handle.read()
                with open(req["classification"], encoding="utf-8") as handle:
                    classification = handle.read()
                runtime = semalume_py.Runtime(grammar, classification)
                language = req["language"]
            with open(req["model"], encoding="utf-8") as handle:
                model = handle.read()
            payload = runtime.format_json(
                req["input"], model, req["mode"],
                req.get("start"), req.get("end"), req.get("offset"), req.get("typed")
            )
            result = json.loads(payload)
            sys.stdout.write(json.dumps({"ok": True, "result": result}) + "\n")
        except Exception as error:  # noqa: BLE001
            sys.stdout.write(json.dumps({"ok": False, "error": f"{type(error).__name__}: {error}"}) + "\n")
        sys.stdout.flush()
  PY

  TS_SCRIPT = <<~'JS'
    const fs = require("fs");
    const readline = require("readline");
    const { Runtime } = require(process.argv[1] + "/index.js");
    let runtime = null;
    let language = null;
    const rl = readline.createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const req = JSON.parse(line);
      let payload;
      try {
        if (req.language !== language) {
          runtime = new Runtime(
            fs.readFileSync(req.grammar, "utf8"),
            fs.readFileSync(req.classification, "utf8")
          );
          language = req.language;
        }
        const model = fs.readFileSync(req.model, "utf8");
        const result = JSON.parse(
          runtime.formatJson(
            req.input, model, req.mode,
            req.start == null ? undefined : req.start,
            req.end == null ? undefined : req.end,
            req.offset == null ? undefined : req.offset,
            req.typed == null ? undefined : req.typed
          )
        );
        payload = { ok: true, result };
      } catch (error) {
        payload = { ok: false, error: String(error && error.message ? error.message : error) };
      }
      process.stdout.write(JSON.stringify(payload) + "\n");
    });
  JS

  class Session
    def initialize(label, command, env = {})
      @label = label
      @stdin, @stdout, @stderr, @wait = Open3.popen3(env, *command)
      @stderr_thread = Thread.new { @stderr.read }
    end

    def request(payload)
      @stdin.puts(JSON.generate(payload))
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

  def rust_format(options, artifacts_dir, vector)
    language = vector["language"]
    grammar = File.join(artifacts_dir, "languages", language, "#{language}.parg.json")
    classification = File.join(artifacts_dir, "languages", language, "#{language}.smls.json")
    model = File.join(artifacts_dir, "formatting", "#{language}.smlf.json")
    extra = case vector["mode"]
            when "range" then ["--range", "#{vector['start']}:#{vector['end']}"]
            when "on-type" then ["--on-type", vector["typed"], "--offset", vector["offset"].to_s]
            else []
            end
    Tempfile.create(["parity", ".txt"]) do |file|
      file.binmode
      file.write(vector["input"])
      file.flush
      stdout, stderr, status = Open3.capture3(options[:semalume_rs], "format",
                                               "--grammar", grammar, "--classification", classification,
                                               "--input", file.path, "--model", model, *extra)
      raise "rust format failed: #{stderr}" unless status.success?

      JSON.parse(stdout)
    end
  end

  def runtime_available(runtime, options)
    case runtime
    when "rust" then File.executable?(options[:semalume_rs])
    when "ruby" then File.directory?(File.join(options[:ruby_root], "lib"))
    when "python" then File.directory?(options[:python_root])
    when "typescript" then File.file?(File.join(options[:ts_root], "index.js"))
    else false
    end
  end

  def open_session(runtime, options)
    case runtime
    when "ruby"
      Session.new("ruby", [options[:ruby], "-I#{File.join(options[:ruby_root], 'lib')}", "-e", RUBY_SCRIPT])
    when "python"
      Session.new("python", [options[:python], "-u", "-c", PYTHON_SCRIPT],
                  { "PYTHONPATH" => [options[:python_root], ENV["PYTHONPATH"]].compact.join(File::PATH_SEPARATOR) })
    when "typescript"
      Session.new("typescript", [options[:node], "-e", TS_SCRIPT, options[:ts_root]])
    end
  end

  def check_result(vector, runtime, result)
    failures = []
    failures << "formatted mismatch" unless result["formatted"] == vector["formatted"]
    failures << "edits mismatch" unless result["edits"] == vector["edits"]
    failures << "language mismatch" unless result["language"] == vector["language"]
    failures << "mode mismatch" unless result["mode"] == vector["mode"]
    failures << "kind mismatch" unless result["kind"] == "semalume.format-edits"
    failures << "schema_version mismatch" unless result["schema_version"] == "1.0.0"
    failures
  end

  def main(argv)
    options = {
      semalume_rs: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      ruby_root: File.expand_path("../../semalume-ruby", __dir__),
      python_root: File.expand_path("../../semalume-py", __dir__),
      ts_root: File.expand_path("../../semalume-ts", __dir__),
      ruby: "ruby",
      python: "python3",
      node: "node",
      artifacts_dir: File.expand_path("../../build/artifacts", __dir__),
      fixture: File.join(ROOT, "conformance", "format-parity.json"),
      receipt: File.join(ROOT, "receipts", "format-parity.json"),
      report: File.join(ROOT, "receipts", "format-parity.txt"),
      runtimes: %w[rust ruby python typescript],
      require_all: false,
      check: false
    }
    OptionParser.new do |parser|
      parser.on("--semalume-rs PATH") { |value| options[:semalume_rs] = value }
      parser.on("--ruby-root DIR") { |value| options[:ruby_root] = value }
      parser.on("--python-root DIR") { |value| options[:python_root] = value }
      parser.on("--ts-root DIR") { |value| options[:ts_root] = value }
      parser.on("--ruby PATH") { |value| options[:ruby] = value }
      parser.on("--python PATH") { |value| options[:python] = value }
      parser.on("--node PATH") { |value| options[:node] = value }
      parser.on("--artifacts-dir DIR") { |value| options[:artifacts_dir] = value }
      parser.on("--fixture PATH") { |value| options[:fixture] = value }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
      parser.on("--runtimes LIST") { |value| options[:runtimes] = value.split(",").map(&:strip) }
      parser.on("--require-all", "fail when a requested runtime is unavailable") { options[:require_all] = true }
      parser.on("--check", "verify committed receipt/report match without writing") { options[:check] = true }
    end.parse!(argv)

    fixture = JSON.parse(File.read(options[:fixture]))
    schema_errors = Semalume::DataSupport.schema_errors(fixture, File.join(ROOT, "schema", "format-parity.schema.json"))
    raise "fixture schema: #{schema_errors.join('; ')}" unless schema_errors.empty?

    vectors = fixture["vectors"]
    results = []
    check = ->(name, passed) { results << { "name" => name, "passed" => passed } }
    skipped = {}
    active = []
    options[:runtimes].each do |runtime|
      unless runtime_available(runtime, options)
        skipped[runtime] = "runtime root or binary not found"
        check.call("runtime/#{runtime}: available", false) if options[:require_all]
        next
      end
      active << runtime
    end

    sessions = {}
    active.each do |runtime|
      next if runtime == "rust"

      begin
        sessions[runtime] = open_session(runtime, options)
      rescue StandardError => e
        check.call("runtime/#{runtime}: start failed", false)
        skipped[runtime] = e.message
        active.delete(runtime)
      end
    end

    begin
      vectors.each do |vector|
        language = vector["language"]
        artifacts = {
          grammar: File.join(options[:artifacts_dir], "languages", language, "#{language}.parg.json"),
          classification: File.join(options[:artifacts_dir], "languages", language, "#{language}.smls.json"),
          model: File.join(options[:artifacts_dir], "formatting", "#{language}.smlf.json")
        }
        unless artifacts.values.all? { |path| File.file?(path) }
          check.call("#{vector['name']}: artifacts present", false)
          next
        end
        outputs = {}
        active.each do |runtime|
          begin
            result = if runtime == "rust"
                       rust_format(options, options[:artifacts_dir], vector)
                     else
                       payload = sessions[runtime].request(
                         "language" => language,
                         "grammar" => artifacts[:grammar],
                         "classification" => artifacts[:classification],
                         "model" => artifacts[:model],
                         "input" => vector["input"],
                         "mode" => vector["mode"],
                         "start" => vector["start"],
                         "end" => vector["end"],
                         "offset" => vector["offset"],
                         "typed" => vector["typed"]
                       )
                       raise payload["error"] unless payload["ok"]

                       payload["result"]
                     end
            failures = check_result(vector, runtime, result)
            check.call("#{vector['name']}/#{runtime}: result matches fixture", failures.empty?)
            outputs[runtime] = canonical_json(result)
          rescue StandardError => e
            check.call("#{vector['name']}/#{runtime}: #{e.message.lines.first.to_s.strip}", false)
          end
        end
        if outputs.length > 1
          check.call("#{vector['name']}: byte-identical across runtimes", outputs.values.uniq.length == 1)
        end
      end
    ensure
      sessions.each_value do |session|
        session.close
      rescue StandardError
        nil
      end
    end

    failures = results.reject { |result| result["passed"] }
    receipt = {
      "kind" => "semalume.format-parity-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_parity.rb",
      "runtimes" => active,
      "skipped" => skipped.sort.to_h,
      "vectors" => vectors.length,
      "languages" => vectors.map { |vector| vector["language"] }.uniq.sort,
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures.map { |failure| failure["name"] },
      "results" => results
    }
    receipt_json = JSON.pretty_generate(receipt) + "\n"
    report_text = if failures.empty?
                    "Format parity: #{receipt['passed']} checks passed across #{active.length} runtimes " \
                      "(#{active.join(', ')}) and #{vectors.length} vectors (#{receipt['languages'].length} languages)\n"
                  else
                    "Format parity failures: #{failures.map { |failure| failure['name'] }.join(', ')}\n"
                  end

    if options[:check]
      current_receipt = File.file?(options[:receipt]) ? File.read(options[:receipt]) : ""
      current_report = File.file?(options[:report]) ? File.read(options[:report]) : ""
      if current_receipt != receipt_json || current_report != report_text
        warn "Format parity receipt drift: #{options[:receipt]} (run without --check to refresh)"
        return 1
      end
    else
      File.write(options[:receipt], receipt_json)
      File.write(options[:report], report_text)
    end

    if failures.empty?
      puts report_text.strip
      0
    else
      warn report_text.strip
      1
    end
  rescue StandardError => e
    warn "format_parity: error: #{e.message}"
    1
  end
end

exit(FormatParity.main(ARGV)) if $PROGRAM_NAME == __FILE__
