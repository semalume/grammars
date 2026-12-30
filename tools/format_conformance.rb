#!/usr/bin/env ruby
# frozen_string_literal: true

# Formatting conformance: exercises the SML4 block and token formatting models
# (formatting/*.smlf) over the formatting corpus fixtures across
# full/range/on-type formatting, checking schema validity, coverage of the
# required case categories, determinism, minimality, idempotence and
# token/trivia (non-whitespace) preservation.

require "etc"
require "json"
require "open3"
require "optparse"
require "tempfile"

require_relative "lib/data_support"

module FormatConformance
  ROOT = File.expand_path("..", __dir__)
  REQUIRED_TAGS = %w[trivia crlf unicode malformed idempotence].freeze

  module_function

  def signature(text)
    text.each_char.reject { |character| character.match?(/\s/) }.join
  end

  def run_format(bin, grammar, classification, model, input, extra)
    Tempfile.create(["format-input", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      args = [bin, "format", "--grammar", grammar, "--classification", classification,
              "--input", file.path, "--model", model] + extra
      stdout, stderr, status = Open3.capture3(*args)
      raise "format failed: #{stderr}" unless status.success?

      JSON.parse(stdout)
    end
  end

  def schema_path(name)
    File.join(ROOT, "schema", name)
  end

  def validate_model_artifact(language, path)
    artifact = JSON.parse(File.read(path))
    errors = Semalume::DataSupport.schema_errors(artifact, schema_path("formatting-model.schema.json"))
    errors << "$.language: expected #{language.inspect}, got #{artifact['language'].inspect}" unless artifact["language"] == language
    errors
  rescue JSON::ParserError => e
    ["invalid JSON: #{e.message}"]
  end

  def validate_corpus(language, path)
    corpus = JSON.parse(File.read(path))
    errors = Semalume::DataSupport.schema_errors(corpus, schema_path("formatting-corpus.schema.json"))
    errors << "$.language: expected #{language.inspect}, got #{corpus['language'].inspect}" unless corpus["language"] == language
    return [corpus, errors] unless errors.empty?

    section_names = {
      "document" => Array(corpus["document_cases"]).map { |entry| entry["name"] },
      "range" => Array(corpus["range_cases"]).map { |entry| entry["name"] },
      "on_type" => Array(corpus["on_type_cases"]).map { |entry| entry["name"] }
    }
    section_names.each do |section, names|
      duplicates = names.tally.select { |_name, count| count > 1 }.keys
      errors << "$.#{section}_cases: duplicate case names #{duplicates.join(', ')}" unless duplicates.empty?
    end

    document_cases = Array(corpus["document_cases"])
    tags = document_cases.flat_map { |entry| Array(entry["tags"]) }
    REQUIRED_TAGS.each do |tag|
      errors << "coverage: no document case tagged #{tag.inspect}" unless tags.include?(tag)
    end
    errors << "coverage: range_cases must not be empty" if Array(corpus["range_cases"]).empty?
    errors << "coverage: on_type_cases must not be empty" if Array(corpus["on_type_cases"]).empty?

    Array(corpus["known_issues"]).each_with_index do |issue, index|
      case_section, case_name = issue["case"].to_s.split("/", 2)
      unless %w[document range on_type].include?(case_section) && case_name
        errors << "$.known_issues[#{index}]: case must be <document|range|on_type>/<name>"
        next
      end
      unless section_names[case_section].include?(case_name)
        errors << "$.known_issues[#{index}]: unknown case #{issue['case'].inspect}"
      end
    end
    Array(corpus["known_issues"]).map { |issue| [issue["case"], issue["check"]] }.tally.each do |(case_ref, check_name), count|
      errors << "$.known_issues: duplicate entry for #{case_ref}:#{check_name}" if count > 1
    end
    [corpus, errors]
  end

  def known_issue_map(corpus, language)
    Array(corpus["known_issues"]).each_with_object({}) do |issue, map|
      map["#{language}/#{issue['case']}: #{issue['check']}"] = issue["reason"]
    end
  end

  def process_language(language, options)
    state = { results: [], known_hits: {}, documents: 0, ranges: 0, on_types: 0, tag_counts: Hash.new(0), ok: false }
    check = lambda do |name, passed, known = nil|
      state[:results] << { "name" => name, "passed" => passed, "known_issue" => !known.nil? }
      state[:known_hits][name] = known if !passed && known
    end

    corpus_path = File.join(options[:corpus_dir], "#{language}.json")
    unless File.file?(corpus_path)
      check.call("#{language}/coverage: corpus fixture", false)
      return state
    end
    corpus, corpus_errors = validate_corpus(language, corpus_path)
    unless corpus_errors.empty?
      corpus_errors.each { |error| check.call("#{language}/schema: #{error}", false) }
      return state
    end
    known = known_issue_map(corpus, language)
    Array(corpus["document_cases"]).each do |entry|
      Array(entry["tags"]).each { |tag| state[:tag_counts][tag] += 1 }
    end

    model = File.join(options[:artifacts_dir], "formatting", "#{language}.smlf.json")
    grammar = File.join(options[:artifacts_dir], "languages", language, "#{language}.parg.json")
    classification = File.join(options[:artifacts_dir], "languages", language, "#{language}.smls.json")
    missing = [model, grammar, classification].reject { |path| File.file?(path) }
    unless missing.empty?
      check.call("#{language}/artifacts: missing #{missing.map { |path| File.basename(path) }.join(', ')}", false)
      return state
    end
    model_errors = validate_model_artifact(language, model)
    unless model_errors.empty?
      model_errors.each { |error| check.call("#{language}/model schema: #{error}", false) }
      return state
    end
    state[:ok] = true

    Array(corpus["document_cases"]).each do |test_case|
      state[:documents] += 1
      input = test_case["input"]
      expected = test_case["formatted"]
      name = "#{language}/document/#{test_case['name']}"
      result = run_format(options[:bin], grammar, classification, model, input, [])
      formatted = result["formatted"]
      check.call("#{name}: formatted", formatted == expected, known["#{name}: formatted"])
      edits = result["edits"]
      if formatted == input
        check.call("#{name}: no edits when unchanged", edits.empty?, known["#{name}: no edits when unchanged"])
        next
      end

      check.call("#{name}: minimal single edit", edits.length == 1, known["#{name}: minimal single edit"])
      first_diff = (0...[input.bytesize, formatted.bytesize].min).find do |index|
        input.getbyte(index) != formatted.getbyte(index)
      end
      check.call("#{name}: edit starts at first difference", edits.dig(0, "start") == first_diff,
                 known["#{name}: edit starts at first difference"])
      check.call("#{name}: token/trivia preservation", signature(input) == signature(formatted),
                 known["#{name}: token/trivia preservation"])
      again = run_format(options[:bin], grammar, classification, model, formatted, [])
      check.call("#{name}: idempotent", again["edits"].empty?, known["#{name}: idempotent"])
    end

    Array(corpus["range_cases"]).each do |test_case|
      state[:ranges] += 1
      input = test_case["input"]
      expected = test_case["formatted"]
      start = test_case["start"]
      ending = test_case["end"]
      name = "#{language}/range/#{test_case['name']}"
      extra = ["--range", "#{start}:#{ending}"]
      result = run_format(options[:bin], grammar, classification, model, input, extra)
      formatted = result["formatted"]
      check.call("#{name}: formatted", formatted == expected, known["#{name}: formatted"])
      check.call("#{name}: token/trivia preservation", signature(input) == signature(formatted),
                 known["#{name}: token/trivia preservation"])
      check.call("#{name}: edits within range",
                 result["edits"].all? { |edit| edit["start"] >= start && edit["end"] <= ending },
                 known["#{name}: edits within range"])
      if formatted == input
        check.call("#{name}: no edits when unchanged", result["edits"].empty?,
                   known["#{name}: no edits when unchanged"])
      else
        check.call("#{name}: edit present when changed", !result["edits"].empty?,
                   known["#{name}: edit present when changed"])
        again = run_format(options[:bin], grammar, classification, model, formatted, extra)
        check.call("#{name}: idempotent", again["edits"].empty?, known["#{name}: idempotent"])
      end
    end

    Array(corpus["on_type_cases"]).each do |test_case|
      state[:on_types] += 1
      input = test_case["input"]
      expected = test_case["formatted"]
      name = "#{language}/on_type/#{test_case['name']}"
      extra = ["--on-type", test_case["typed"], "--offset", test_case["offset"].to_s]
      result = run_format(options[:bin], grammar, classification, model, input, extra)
      formatted = result["formatted"]
      check.call("#{name}: formatted", formatted == expected, known["#{name}: formatted"])
      check.call("#{name}: token/trivia preservation", signature(input) == signature(formatted),
                 known["#{name}: token/trivia preservation"])
      if formatted == input
        check.call("#{name}: no edits when unchanged", result["edits"].empty?,
                   known["#{name}: no edits when unchanged"])
      else
        check.call("#{name}: edit present when changed", !result["edits"].empty?,
                   known["#{name}: edit present when changed"])
        again = run_format(options[:bin], grammar, classification, model, formatted, extra)
        check.call("#{name}: idempotent", again["edits"].empty?, known["#{name}: idempotent"])
      end
    end
    state
  rescue StandardError => e
    state[:results] << { "name" => "#{language}/error: #{e.message}", "passed" => false, "known_issue" => false }
    state[:ok] = false
    state
  end

  def main(argv)
    options = {
      bin: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      model_dir: File.join(ROOT, "formatting"),
      corpus_dir: File.join(ROOT, "formatting", "corpus"),
      artifacts_dir: File.expand_path("../../build/artifacts", __dir__),
      receipt: File.join(ROOT, "receipts", "format-conformance.json"),
      report: File.join(ROOT, "receipts", "format-conformance.txt"),
      jobs: [[Etc.nprocessors, 2].max, 8].min,
      check: false
    }
    OptionParser.new do |parser|
      parser.on("--bin PATH") { |value| options[:bin] = value }
      parser.on("--model-dir DIR") { |value| options[:model_dir] = value }
      parser.on("--corpus-dir DIR") { |value| options[:corpus_dir] = value }
      parser.on("--artifacts-dir DIR") { |value| options[:artifacts_dir] = value }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
      parser.on("--jobs N") { |value| options[:jobs] = [value.to_i, 1].max }
      parser.on("--check", "verify committed receipt/report match without writing") { options[:check] = true }
    end.parse!(argv)

    results = []
    known_issue_hits = {}
    model_ids = Dir.glob(File.join(options[:model_dir], "*.smlf")).sort.map { |path| File.basename(path, ".smlf") }
    corpus_ids = Dir.glob(File.join(options[:corpus_dir], "*.json")).sort.map { |path| File.basename(path, ".json") }
    (model_ids - corpus_ids).each { |language| results << { "name" => "#{language}/coverage: corpus fixture", "passed" => false, "known_issue" => false } }
    (corpus_ids - model_ids).each { |language| results << { "name" => "#{language}/coverage: formatting model", "passed" => false, "known_issue" => false } }

    states = Array.new(model_ids.length)
    queue = Queue.new
    model_ids.each_with_index { |language, index| queue << [language, index] }
    worker_count = [options[:jobs], model_ids.length].min
    workers = Array.new(worker_count) do
      Thread.new do
        loop do
          language, index = begin
            queue.pop(true)
          rescue ThreadError
            break
          end
          states[index] = process_language(language, options)
        end
      end
    end
    workers.each(&:join)

    languages = 0
    documents = 0
    ranges = 0
    on_types = 0
    tag_counts = Hash.new(0)
    states.each do |state|
      results.concat(state[:results])
      state[:known_hits].each { |name, reason| known_issue_hits[name] = reason }
      documents += state[:documents]
      ranges += state[:ranges]
      on_types += state[:on_types]
      state[:tag_counts].each { |tag, count| tag_counts[tag] += count }
      languages += 1 if state[:ok]
    end

    known_failures = known_issue_hits.keys.sort
    expected_known = Dir.glob(File.join(options[:corpus_dir], "*.json")).sort.flat_map do |path|
      corpus = JSON.parse(File.read(path))
      Array(corpus["known_issues"]).map { |issue| "#{corpus['language']}/#{issue['case']}: #{issue['check']}" }
    end
    # A declared known issue that now passes is stale and fails the gate.
    expected_known.uniq.sort.each do |name|
      next if known_failures.include?(name)

      results << { "name" => "#{name}: stale known issue (check now passes)", "passed" => false, "known_issue" => false }
    end

    failures = results.reject { |result| result["passed"] || known_failures.include?(result["name"]) }
    receipt = {
      "kind" => "semalume.format-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/format_conformance.rb",
      "languages" => languages,
      "documents" => documents,
      "ranges" => ranges,
      "on_type" => on_types,
      "tag_counts" => tag_counts.sort.to_h,
      "checks" => results.length,
      "passed" => results.count { |result| result["passed"] },
      "known_failures" => known_failures,
      "failures" => failures.map { |failure| failure["name"] },
      "results" => results,
    }
    receipt_json = JSON.pretty_generate(receipt) + "\n"
    report_text = if failures.empty?
                    known_note = known_failures.empty? ? "" : ", #{known_failures.length} known failure(s)"
                    "Format conformance: #{results.count { |result| result['passed'] }} checks passed#{known_note} " \
                      "across #{languages} languages\n"
                  else
                    "Format conformance failures: #{failures.map { |f| f['name'] }.join(', ')}\n"
                  end

    if options[:check]
      current_receipt = File.file?(options[:receipt]) ? File.read(options[:receipt]) : ""
      current_report = File.file?(options[:report]) ? File.read(options[:report]) : ""
      if current_receipt != receipt_json || current_report != report_text
        warn "Format conformance receipt drift: #{options[:receipt]} (run without --check to refresh)"
        return 1
      end
      puts report_text.strip
      return failures.empty? ? 0 : 1
    end

    File.write(options[:receipt], receipt_json)
    File.write(options[:report], report_text)
    if failures.empty?
      puts report_text.strip
      0
    else
      warn report_text.strip
      1
    end
  rescue StandardError => e
    warn "format_conformance: error: #{e.message}"
    1
  end
end

exit(FormatConformance.main(ARGV)) if $PROGRAM_NAME == __FILE__
