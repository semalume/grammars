#!/usr/bin/env ruby
# frozen_string_literal: true

# Machine-readable competitive benchmark receipt: Semalume runtimes (Rust,
# Ruby/Magnus, Python/PyO3, TypeScript/wasm) versus Rouge, Pygments, Prism
# (Ruby parser), PrismJS, tree-sitter-json and Lezer JSON on the same input.
# All engines are warmed up before timing. Parser baselines (tree-sitter,
# Lezer, Prism parse) measure parse-only work — they are not highlighters —
# and the receipt records each engine's kind so comparisons stay honest.

require "digest"
require "json"
require "open3"
require "optparse"

module BenchHarness
  RUBY_SCRIPT = <<~'RB'
    require "json"
    require "semalume"
    g = File.read(ARGV[0]); c = File.read(ARGV[1]); input = File.read(ARGV[2]); n = ARGV[3].to_i
    rt = Semalume::Runtime.new(grammar_json: g, classification_json: c)
    3.times { rt.tokenize(input) }
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    tokens = 0
    n.times { tokens = rt.tokenize(input).tokens.size }
    ns = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1e9).to_i
    puts JSON.generate({ "engine" => "ruby-magnus", "kind" => "highlighter", "iterations" => n, "elapsed_ns" => ns, "tokens" => tokens, "bytes" => input.bytesize })
  RB
  PYTHON_SCRIPT = <<~'PY'
    import json, sys, time
    import semalume_py
    g = open(sys.argv[1]).read(); c = open(sys.argv[2]).read()
    input = open(sys.argv[3], newline="").read(); n = int(sys.argv[4])
    rt = semalume_py.Runtime(g, c)
    for _ in range(3):
        rt.tokenize(input)
    t0 = time.perf_counter()
    tokens = 0
    for _ in range(n):
        tokens = len(rt.tokenize(input).tokens)
    ns = int((time.perf_counter() - t0) * 1e9)
    print(json.dumps({"engine": "python-pyo3", "kind": "highlighter", "iterations": n, "elapsed_ns": ns, "tokens": tokens, "bytes": len(input.encode())}))
  PY
  TS_SCRIPT = <<~'JS'
    const fs = require("fs");
    const { Runtime } = require(process.argv[1] + "/index.js");
    const g = fs.readFileSync(process.argv[2], "utf8");
    const c = fs.readFileSync(process.argv[3], "utf8");
    const input = fs.readFileSync(process.argv[4], "utf8");
    const n = parseInt(process.argv[5], 10);
    const rt = new Runtime(g, c);
    for (let i = 0; i < 3; i++) rt.tokenize(input);
    const t0 = process.hrtime.bigint();
    let tokens = 0;
    for (let i = 0; i < n; i++) tokens = rt.tokenize(input).tokens.length;
    const ns = Number(process.hrtime.bigint() - t0);
    console.log(JSON.stringify({ engine: "typescript-wasm", kind: "highlighter", iterations: n, elapsed_ns: ns, tokens, bytes: Buffer.byteLength(input) }));
  JS
  ROUGE_SCRIPT = <<~'RB'
    require "json"
    require "rouge"
    tag = ARGV[0]; input = File.read(ARGV[1]); n = ARGV[2].to_i
    lexer = Rouge::Lexer.find(tag)
    3.times { lexer.lex(input).to_a }
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    tokens = 0
    n.times { tokens = lexer.lex(input).to_a.size }
    ns = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1e9).to_i
    puts JSON.generate({ "engine" => "rouge-#{Rouge.version}", "kind" => "lexer", "iterations" => n, "elapsed_ns" => ns, "tokens" => tokens, "bytes" => input.bytesize })
  RB
  PYGMENTS_SCRIPT = <<~'PY'
    import json, sys, time
    import pygments
    from pygments.lexers import get_lexer_by_name
    name = sys.argv[1]; input = open(sys.argv[2], newline="").read(); n = int(sys.argv[3])
    lexer = get_lexer_by_name(name)
    for _ in range(3):
        list(lexer.get_tokens(input))
    t0 = time.perf_counter()
    tokens = 0
    for _ in range(n):
        tokens = len(list(lexer.get_tokens(input)))
    ns = int((time.perf_counter() - t0) * 1e9)
    print(json.dumps({"engine": "pygments-" + pygments.__version__, "kind": "lexer", "iterations": n, "elapsed_ns": ns, "tokens": tokens, "bytes": len(input.encode())}))
  PY
  PRISM_RUBY_SCRIPT = <<~'RB'
    require "json"
    require "prism"
    input = File.read(ARGV[0]); n = ARGV[1].to_i
    3.times { Prism.parse(input) }
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = nil
    n.times { result = Prism.parse(input) }
    ns = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1e9).to_i
    puts JSON.generate({ "engine" => "prism-ruby-#{Prism::VERSION}", "kind" => "parser", "iterations" => n, "elapsed_ns" => ns, "tokens" => 0, "bytes" => input.bytesize, "errors" => result.errors.size })
  RB

  module_function

  def prismjs_script
    <<~JS
      const fs = require("fs");
      const path = require("path");
      const dir = process.argv[1];
      const Prism = require(path.join(dir, "node_modules/prismjs"));
      require(path.join(dir, "node_modules/prismjs/components/prism-json.js"));
      const version = require(path.join(dir, "node_modules/prismjs/package.json")).version;
      const input = fs.readFileSync(process.argv[2], "utf8");
      const n = parseInt(process.argv[3], 10);
      for (let i = 0; i < 3; i++) Prism.highlight(input, Prism.languages.json, "json");
      const t0 = process.hrtime.bigint();
      let spans = 0, out = "";
      for (let i = 0; i < n; i++) {
        out = Prism.highlight(input, Prism.languages.json, "json");
        spans = (out.match(/<span/g) || []).length;
      }
      const ns = Number(process.hrtime.bigint() - t0);
      console.log(JSON.stringify({ engine: "prismjs-" + version, kind: "highlighter", iterations: n, elapsed_ns: ns, tokens: spans, bytes: Buffer.byteLength(input) }));
    JS
  end

  def lezer_script
    <<~JS
      const fs = require("fs");
      const path = require("path");
      const dir = process.argv[1];
      const { parser } = require(path.join(dir, "node_modules/@lezer/json"));
      const { highlightTree, classHighlighter } = require(path.join(dir, "node_modules/@lezer/highlight"));
      const input = fs.readFileSync(process.argv[2], "utf8");
      const n = parseInt(process.argv[3], 10);
      const run = () => {
        const tree = parser.parse(input);
        let count = 0;
        highlightTree(tree, classHighlighter, (from, to) => { count += 1; });
        return { tree, count };
      };
      for (let i = 0; i < 3; i++) run();
      const t0 = process.hrtime.bigint();
      let result = { tree: null, count: 0 };
      for (let i = 0; i < n; i++) result = run();
      const ns = Number(process.hrtime.bigint() - t0);
      console.log(JSON.stringify({ engine: "lezer-json", kind: "parser+highlight", iterations: n, elapsed_ns: ns, tokens: result.count, bytes: Buffer.byteLength(input), treeLength: result.tree.length }));
    JS
  end

  def run(*command, env: {})
    stdout, stderr, status = Open3.capture3(env, *command)
    raise "failed (#{status.exitstatus}): #{command.first(3).join(' ')}\n#{stderr}" unless status.success?

    JSON.parse(stdout)
  end

  def main(argv)
    root = File.expand_path("../..", __dir__)
    options = {
      grammar: File.join(root, "build/artifacts/languages/json/json.parg.json"),
      classification: File.join(root, "build/artifacts/languages/json/json.smls.json"),
      rouge_tag: "json",
      pygments_tag: "json",
      input: nil,
      iterations: 50,
      receipt: nil,
      roots: root,
      baselines_dir: "/tmp/npm-bench",
    }
    OptionParser.new do |parser|
      parser.on("--grammar PATH") { |v| options[:grammar] = v }
      parser.on("--classification PATH") { |v| options[:classification] = v }
      parser.on("--rouge-tag TAG") { |v| options[:rouge_tag] = v }
      parser.on("--pygments-tag TAG") { |v| options[:pygments_tag] = v }
      parser.on("--language LANG") { |v| options[:language] = v }
      parser.on("--input PATH") { |v| options[:input] = v }
      parser.on("--iterations N", Integer) { |v| options[:iterations] = v }
      parser.on("--receipt PATH") { |v| options[:receipt] = v }
      parser.on("--roots DIR") { |v| options[:roots] = v }
      parser.on("--baselines-dir DIR") { |v| options[:baselines_dir] = v }
    end.parse!(argv)
    raise "--input PATH is required" unless options[:input]

    results = {}
    results["rust"] = run("#{options[:roots]}/semalume-rs/target/release/examples/bench",
                          options[:grammar], options[:classification], options[:input], options[:iterations].to_s)
                  .merge("kind" => "highlighter")
    results["ruby-magnus"] = run("ruby", "-I#{options[:roots]}/semalume-ruby/lib", "-e", RUBY_SCRIPT,
                                 options[:grammar], options[:classification], options[:input], options[:iterations].to_s)
    results["python-pyo3"] = run("python3", "-c", PYTHON_SCRIPT, options[:grammar], options[:classification],
                                 options[:input], options[:iterations].to_s,
                                 env: { "PYTHONPATH" => "#{options[:roots]}/semalume-py" })
    results["typescript-wasm"] = run("node", "-e", TS_SCRIPT, "#{options[:roots]}/semalume-ts",
                                     options[:grammar], options[:classification], options[:input], options[:iterations].to_s)
    results["rouge"] = run("ruby", "-e", ROUGE_SCRIPT, options[:rouge_tag], options[:input], options[:iterations].to_s)

    skipped = {}
    begin
      results["pygments"] = run("python3", "-c", PYGMENTS_SCRIPT, options[:pygments_tag], options[:input], options[:iterations].to_s)
    rescue StandardError => e
      skipped["pygments"] = e.message.lines.first.to_s.strip
    end
    begin
      results["prism-ruby"] = run("ruby", "-e", PRISM_RUBY_SCRIPT, options[:input], options[:iterations].to_s)
    rescue StandardError => e
      skipped["prism-ruby"] = e.message.lines.first.to_s.strip
    end
    begin
      results["prismjs"] = run("node", "-e", prismjs_script, options[:baselines_dir], options[:input], options[:iterations].to_s)
    rescue StandardError => e
      skipped["prismjs"] = e.message.lines.first.to_s.strip
    end
    begin
      results["tree-sitter-json"] = run("#{options[:roots]}/semalume-rs/target/release/examples/tsbench",
                                        options[:input], options[:iterations].to_s).merge("kind" => "parser")
    rescue StandardError => e
      skipped["tree-sitter-json"] = e.message.lines.first.to_s.strip
    end
    begin
      results["lezer-json"] = run("node", "-e", lezer_script, options[:baselines_dir], options[:input], options[:iterations].to_s)
    rescue StandardError => e
      skipped["lezer-json"] = e.message.lines.first.to_s.strip
    end

    results.each_value do |r|
      r["per_iteration_us"] = (r["elapsed_ns"] / [r["iterations"], 1].max / 1000.0).round(2)
    end
    rust_us = results["rust"]["per_iteration_us"]
    ratios = {}
    results.each do |name, r|
      ratios[name] = rust_us.positive? ? (r["per_iteration_us"] / rust_us).round(2) : nil
    end
    input_bytes = File.binread(options[:input])
    receipt = {
      "kind" => "semalume.benchmark-receipt",
      "schema_version" => "1.0.0",
      "language" => options[:language] || options[:rouge_tag],
      "input" => {
        "path" => options[:input],
        "bytes" => input_bytes.bytesize,
        "sha256" => Digest::SHA256.hexdigest(input_bytes),
      },
      "iterations" => options[:iterations],
      "warmup" => 3,
      "host" => {
        "platform" => RUBY_PLATFORM,
        "ruby" => RUBY_VERSION,
        "rust" => `rustc --version 2>/dev/null`.strip,
        "node" => `node --version 2>/dev/null`.strip,
        "python" => `python3 --version 2>&1`.strip,
      },
      "results" => results,
      "skipped" => skipped,
      "ratios_vs_rust" => ratios,
      "note" => "In-process wall time per iteration on the same runner after warmup. Each engine's `kind` distinguishes highlighters, lexers, and parser-only baselines (tree-sitter, Lezer, Prism parse). Compare per_iteration_us within the same kind.",
      "waiver_or_plan" => {
        "status" => "documented",
        "details" => "Semalume's Rust engine runs sealed PARG artifacts; compiled tokenizer plans (semalume-codegen) are available through the shared compiled-plan runtime (embedded for top languages and loadable from verified bundle/cache roles), with the interpreter as fallback. On the JSON input its per-iteration time is recorded in ratios_vs_rust. Where it trails specialized native parsers (tree-sitter/Lezer) or hand-written lexers, the receipt records the measured ratio rather than claiming parity; zero-copy artifact loading remains future work.",
      },
    }
    if options[:receipt]
      File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
    end
    puts JSON.pretty_generate(results.transform_values { |r| { "kind" => r["kind"], "per_iteration_us" => r["per_iteration_us"], "tokens" => r["tokens"] } })
    puts "ratios vs rust: #{ratios.inspect}"
  end
end

BenchHarness.main(ARGV) if $PROGRAM_NAME == __FILE__
