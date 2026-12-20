#!/usr/bin/env ruby
# frozen_string_literal: true

# Projection-equivalence gate for a Semalume lite language derived from its
# deep PARG grammar (the deep-grammar program, semalume/grammars#126).
#
# The canonical grammar of a language is the deep PARG grammar in
# parsanol/grammars; the Semalume lite language (grammar + appearance
# bindings + golden corpus) is its filtered projection, derived with
# `semalume-rs tailor`. This gate re-runs the derivation and verifies:
#
#   1. the derived grammar and bindings do not drift from the committed
#      languages/<id>/<id>.parg and <id>.smls (use --write to refresh them);
#   2. the derivation has no mixed-role captures, and every input the deep
#      grammar rejects is a recovery-tagged corpus case;
#   3. with --artifacts-dir, the compiled artifacts tokenize every corpus
#      case to the golden token stream recorded in corpus.json
#      (tokens(lite) == project(parse(deep))).
#
# Usage:
#   ruby tools/tailor_lite_grammar.rb \
#     --deep-grammar ../parsanol/grammars/grammars/ladl.parg \
#     --semalume-bin ../semalume-rs/target/release/semalume-rs \
#     --artifacts-dir ../build/artifacts [--language ladl] [--check] [--write]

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

  # Failed deep-parse inputs reported by the tailor run. Only recovery-tagged
  # corpus cases may fail to parse with the canonical deep grammar.
  def unexpected_parse_failures(report, corpus)
    failures = Array(report["parse_failures"])
    recovery_names = corpus["cases"].select { |c| Array(c["tags"]).include?("recovery") }.map { |c| c["name"] }
    failures.reject do |failure|
      recovery_names.any? { |name| failure.start_with?("#{name}:") }
    end
  end

  def mixed_role_captures(report)
    report["mixed_role_captures"] || {}
  end

  # Writes derived files into the language directory when --write is given;
  # otherwise reports drift between the committed and freshly derived files.
  def sync_derived_files(derived_dir:, language_dir:, language:, write:)
    drift = []
    %w[parg smls].each do |extension|
      name = "#{language}.#{extension}"
      derived = File.join(derived_dir, name)
      committed = File.join(language_dir, name)
      if !File.file?(committed)
        drift << "missing committed #{committed}"
      elsif File.binread(derived) != File.binread(committed)
        if write
          FileUtils.cp(derived, committed)
        else
          drift << "#{name} drifted from the deep grammar derivation"
        end
      end
    end
    drift
  end

  def run_tailor(semalume_bin:, language:, deep_grammar:, vocabulary:, corpus:, out_dir:,
                 deep_corpus: nil)
    command = [semalume_bin, "tailor",
               "--language", language,
               "--deep-grammar", deep_grammar,
               "--vocabulary", vocabulary,
               "--semalume-corpus", corpus,
               "--out-dir", out_dir]
    command += ["--deep-corpus", deep_corpus] if deep_corpus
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

  def main(argv)
    options = {
      language: "ladl",
      vocabulary: File.expand_path("../vocabulary/semalume-vocabulary.json", __dir__),
      write: false
    }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/tailor_lite_grammar.rb --deep-grammar FILE [options]"
      opts.on("--language ID", "Language id (default: ladl)") { |value| options[:language] = value }
      opts.on("--deep-grammar FILE", "Path to the canonical deep PARG grammar") { |value| options[:deep_grammar] = value }
      opts.on("--deep-corpus FILE", "parsanol/grammars deep corpus JSON (accept cases included as alignment inputs)") { |value| options[:deep_corpus] = value }
      opts.on("--vocabulary FILE", "Vocabulary path") { |value| options[:vocabulary] = value }
      opts.on("--semalume-bin PATH", "semalume-rs binary") { |value| options[:semalume_bin] = value }
      opts.on("--artifacts-dir DIR", "Compiled artifacts dir (enables the token-stream gate)") { |value| options[:artifacts_dir] = value }
      opts.on("--write", "Update languages/<id>/<id>.{parg,smls} from the derivation") { options[:write] = true }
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
    semalume_bin = resolve_bin(options[:semalume_bin])

    Dir.mktmpdir("tailor-lite-grammar") do |out_dir|
      run_tailor(semalume_bin: semalume_bin, language: language,
                 deep_grammar: File.expand_path(options[:deep_grammar]),
                 vocabulary: options[:vocabulary], corpus: corpus_path, out_dir: out_dir,
                 deep_corpus: options[:deep_corpus] && File.expand_path(options[:deep_corpus]))
      report = JSON.parse(File.read(File.join(out_dir, "tailoring-report.json")))

      errors = []
      failures = unexpected_parse_failures(report, corpus)
      failures.each { |failure| errors << "unexpected deep parse failure: #{failure}" }
      mixed_role_captures(report).each do |capture, info|
        errors << "mixed-role capture #{capture}: #{info.inspect}"
      end
      if report["inputs"].to_i < corpus["cases"].length
        errors << "tailor read #{report['inputs']} inputs, corpus has #{corpus['cases'].length} cases"
      end

      drift = sync_derived_files(derived_dir: out_dir, language_dir: language_dir,
                                 language: language, write: options[:write])
      drift.each { |message| errors << message }

      if options[:artifacts_dir]
        errors.concat(verify_corpus_tokens(semalume_bin: semalume_bin,
                                           artifacts_dir: File.expand_path(options[:artifacts_dir]),
                                           language: language, corpus: corpus))
      end

      if errors.empty?
        puts "tailor gate ok: #{language} — #{report['inputs']} inputs, " \
             "#{Array(report['parse_failures']).length} recovery-tagged parse failures, " \
             "#{report['bindings'].length} bindings, 0 mixed-role captures" \
             "#{options[:artifacts_dir] ? ', token streams equal' : ''}"
        return 0
      end

      errors.each { |message| warn "error: #{message}" }
      1
    end
  rescue OptionParser::ParseError, RuntimeError, Errno::ENOENT => e
    warn "error: #{e.message}"
    1
  end
end

exit(TailorLiteGrammar.main(ARGV)) if $PROGRAM_NAME == __FILE__
