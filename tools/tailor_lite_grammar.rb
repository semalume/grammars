#!/usr/bin/env ruby
# frozen_string_literal: true

# Projection-equivalence gate for a Semalume lite language derived from its
# deep PARG grammar (the deep-grammar program, semalume/grammars#117).
#
# The canonical grammar of a language is the deep PARG grammar in
# parsanol/grammars, and the language's appearance bindings are its committed
# `.smls` source. The Semalume tokenizer grammar is the deterministic
# projection of the deep grammar under those bindings:
#
#   semalume-rs tailor --deep-grammar <parg> --smls <smls>
#
# This gate re-runs that extraction and verifies:
#
#   1. the extracted grammar does not drift from the committed
#      languages/<id>/<id>.parg (use --write to refresh it);
#   2. every rule/path/embed selector in the .smls resolves to a capture
#      exposed by the deep grammar;
#   3. with --artifacts-dir, the compiled artifacts tokenize every corpus
#      case to the golden token stream recorded in corpus.json
#      (tokens(lite) == project(parse(deep))).
#
# Usage:
#   ruby tools/tailor_lite_grammar.rb \
#     --deep-grammar ../parsanol/grammars/grammars/ladl.parg \
#     --semalume-bin ../semalume-rs/target/release/semalume-rs \
#     --artifacts-dir ../build/artifacts [--language ladl] [--check] [--write]

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "tempfile"
require "tmpdir"

module TailorLiteGrammar
  module_function

  def stream_tokens(tokenize_payload)
    Array(tokenize_payload["tokens"]).map do |token|
      [token["offset"], token["length"], token["role"]]
    end
  end

  def corpus_tokens(corpus_case)
    Array(corpus_case["tokens"]).map do |token|
      [token["offset"], token["length"], token["role"]]
    end
  end

  # Returns a list of difference descriptions (empty when equal).
  def compare_streams(expected, actual)
    return [] if expected == actual

    diffs = []
    length = [expected.length, actual.length].max
    length.times do |index|
      next if expected[index] == actual[index]

      diffs << "token #{index}: golden=#{expected[index].inspect} actual=#{actual[index].inspect}"
      break if diffs.length >= 10
    end
    diffs << "token count golden=#{expected.length} actual=#{actual.length}" if expected.length != actual.length
    diffs
  end

  # Writes the extracted grammar into the language directory when --write is
  # given; otherwise reports drift between the committed and freshly extracted
  # grammar. The .smls appearance bindings are an input, not derived.
  def sync_derived_grammar(derived_dir:, language_dir:, language:, write:)
    drift = []
    name = "#{language}.parg"
    derived = File.join(derived_dir, name)
    committed = File.join(language_dir, name)
    if !File.file?(committed)
      drift << "missing committed #{committed}"
    elsif File.binread(derived) != File.binread(committed)
      if write
        FileUtils.cp(derived, committed)
      else
        drift << "#{name} drifted from the deep grammar extraction"
      end
    end
    drift
  end

  def run_tailor(semalume_bin:, language:, deep_grammar:, smls:, out_dir:)
    command = [semalume_bin, "tailor",
               "--language", language,
               "--deep-grammar", deep_grammar,
               "--smls", smls,
               "--out-dir", out_dir]
    stdout, stderr, status = Open3.capture3(*command)
    unless status.success?
      raise "semalume-rs tailor failed (exit #{status.exitstatus}): #{stderr.strip} #{stdout.strip}"
    end
    stdout.strip
  end

  def tokenize(semalume_bin:, grammar:, classification:, input:)
    Tempfile.create(["tailor-gate", ".lml"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      stdout, stderr, status = Open3.capture3(
        semalume_bin, "tokenize",
        "--grammar", grammar, "--classification", classification, "--input", file.path
      )
      unless status.success?
        return [nil, "tokenize failed (exit #{status.exitstatus}): #{stderr.strip}"]
      end
      [JSON.parse(stdout), nil]
    end
  end

  def verify_corpus_tokens(semalume_bin:, artifacts_dir:, language:, corpus:)
    grammar = File.join(artifacts_dir, "languages", language, "#{language}.parg.json")
    classification = File.join(artifacts_dir, "languages", language, "#{language}.smls.json")
    raise "missing compiled artifacts under #{artifacts_dir} (run semalume build first)" unless
      File.file?(grammar) && File.file?(classification)

    errors = []
    corpus["cases"].each do |test_case|
      payload, error = tokenize(semalume_bin: semalume_bin, grammar: grammar,
                                classification: classification, input: test_case["input"])
      if error
        errors << "#{test_case['name']}: #{error}"
        next
      end
      diffs = compare_streams(corpus_tokens(test_case), stream_tokens(payload))
      diffs.each { |diff| errors << "#{test_case['name']}: #{diff}" }
    end
    errors
  end

  def resolve_bin(value)
    return value if value && !value.empty?

    sibling = File.expand_path("../semalume-rs/target/release/semalume-rs", __dir__)
    return sibling if File.executable?(sibling)

    "semalume-rs"
  end

  EMBED_DECLARATION = /\Aembed\s+(\S+)\s+with\s+grammar\s+"\.\.\/([^\/"]+)\/[^"]*"/

  def embed_declarations(smls_source)
    smls_source.each_line.filter_map do |line|
      text = line.split("#").first.to_s.strip
      match = text.match(EMBED_DECLARATION)
      match && { capture: match[1], language: match[2] }
    end
  end

  def bin_version(semalume_bin)
    out, _status = Open3.capture2(semalume_bin, "version")
    out.strip.sub(/\Asemalume-rs\s+/, "")
  end

  # Canonical digest over the stable semantic parts of the extraction report
  # (hashes + selector/capture sets, not the report's machine-local paths), so
  # any selector, embed, capture or source change shows up as manifest drift
  # that must be reviewed (see schema/language-manifest.schema.json).
  def report_digest(report:, embed_count:)
    payload = {
      "bindings_sha256" => report.dig("bindings", "sha256"),
      "deep_grammar_sha256" => report.dig("deep_grammar", "sha256"),
      "derived_grammar_sha256" => report.dig("grammar", "sha256"),
      "embed_count" => embed_count,
      "kept_captures" => report["kept_captures"],
      "selector_count" => report.dig("bindings", "selectors").length,
      "selected_captures" => report["selected_captures"],
      "selectors" => report.dig("bindings", "selectors")
    }
    "sha256:#{Digest::SHA256.hexdigest(JSON.generate(payload))}"
  end

  def projection_provenance(report:, embed_count:, tool_version:)
    {
      "tool" => "semalume-rs tailor",
      "tool_version" => tool_version,
      "deep_grammar_sha256" => report.dig("deep_grammar", "sha256"),
      "bindings_sha256" => report.dig("bindings", "sha256"),
      "derived_grammar_sha256" => report.dig("grammar", "sha256"),
      "selector_count" => report.dig("bindings", "selectors").length,
      "embed_count" => embed_count,
      "report_digest" => report_digest(report: report, embed_count: embed_count)
    }
  end

  # Gated fields: tool_version is provenance-only and must not churn the gate.
  PROJECTION_FIELDS = %w[deep_grammar_sha256 bindings_sha256 derived_grammar_sha256
                         selector_count embed_count report_digest].freeze

  def sync_projection_provenance(language_dir:, provenance:, write:)
    path = File.join(language_dir, "manifest.json")
    manifest = JSON.parse(File.read(path))
    current = manifest["projection"]
    if current && PROJECTION_FIELDS.all? { |field| current[field] == provenance[field] }
      return []
    end
    if write
      manifest["projection"] = provenance
      File.write(path, JSON.pretty_generate(manifest) + "\n")
      return []
    end

    ["manifest projection provenance drifted — review the selector/embed change, " \
     "then re-run with --write (rerun tailor and update manifest.projection)"]
  end

  def verify_embed_closure(root:, smls_source:)
    embed_declarations(smls_source).filter_map do |embed|
      id = embed[:language]
      smls = File.join(root, "languages", id, "#{id}.smls")
      next if File.file?(smls)

      "embed #{embed[:capture]} -> #{id}: missing languages/#{id}/#{id}.smls"
    end
  end

  def main(argv)
    options = {
      language: "ladl",
      write: false
    }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/tailor_lite_grammar.rb --deep-grammar FILE [options]"
      opts.on("--language ID", "Language id (default: ladl)") { |value| options[:language] = value }
      opts.on("--deep-grammar FILE", "Path to the canonical deep PARG grammar") { |value| options[:deep_grammar] = value }
      opts.on("--smls FILE", "Path to the appearance bindings (default: languages/<id>/<id>.smls)") { |value| options[:smls] = value }
      opts.on("--semalume-bin PATH", "semalume-rs binary") { |value| options[:semalume_bin] = value }
      opts.on("--artifacts-dir DIR", "Compiled artifacts dir (enables the token-stream gate)") { |value| options[:artifacts_dir] = value }
      opts.on("--write", "Update languages/<id>/<id>.parg from the extraction") { options[:write] = true }
      opts.on("--check", "Check only (default; fails on drift)") { options[:write] = false }
    end
    parser.parse!(argv)

    if options[:deep_grammar].nil?
      warn "error: --deep-grammar is required"
      return 2
    end

    root = File.expand_path("..", __dir__)
    language = options[:language]
    language_dir = File.join(root, "languages", language)
    corpus_path = File.join(language_dir, "corpus", "corpus.json")
    corpus = JSON.parse(File.read(corpus_path))
    smls_path = options[:smls] || File.join(language_dir, "#{language}.smls")
    semalume_bin = resolve_bin(options[:semalume_bin])

    Dir.mktmpdir("tailor-lite-grammar") do |out_dir|
      run_tailor(semalume_bin: semalume_bin, language: language,
                 deep_grammar: File.expand_path(options[:deep_grammar]),
                 smls: File.expand_path(smls_path), out_dir: out_dir)
      report = JSON.parse(File.read(File.join(out_dir, "extraction-report.json")))
      smls_source = File.read(smls_path)
      embed_count = embed_declarations(smls_source).length

      errors = []
      drift = sync_derived_grammar(derived_dir: out_dir, language_dir: language_dir,
                                   language: language, write: options[:write])
      drift.each { |message| errors << message }
      errors.concat(verify_embed_closure(root: root, smls_source: smls_source))
      errors.concat(sync_projection_provenance(
                      language_dir: language_dir,
                      provenance: projection_provenance(report: report, embed_count: embed_count,
                                                        tool_version: bin_version(semalume_bin)),
                      write: options[:write]
                    ))

      if options[:artifacts_dir]
        errors.concat(verify_corpus_tokens(semalume_bin: semalume_bin,
                                           artifacts_dir: File.expand_path(options[:artifacts_dir]),
                                           language: language, corpus: corpus))
      end

      if errors.empty?
        puts "tailor gate ok: #{language} — #{report['bindings']['selectors'].length} selectors, " \
             "#{embed_count} embeds, #{report['kept_captures'].length} kept captures, " \
             "grammar extraction clean, projection provenance recorded" \
             "#{options[:artifacts_dir] ? ', token streams equal' : ''}"
        return 0
      end

      errors.each { |message| warn "tailor gate: #{message}" }
      1
    end
  end
end

TailorLiteGrammar.main(ARGV) if $PROGRAM_NAME == __FILE__
