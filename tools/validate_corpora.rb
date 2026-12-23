#!/usr/bin/env ruby
# frozen_string_literal: true

# Validates every language corpus against schema/corpus.schema.json and the
# repository invariants:
# - corpus.json is schema-valid (including tag syntax);
# - corpus/cases.json stays in sync with corpus.json (same case names and
#   inputs; cases.json is the build_corpus input, corpus.json the golden);
# - every golden token stream is contiguous and reconstructs the input;
# - coverage report: embedded / CRLF / recovery / diagnostic coverage counts
#   per language, flagging embed/delegate languages with no embedded case.
# Exits non-zero on validation or sync errors; coverage gaps are reported as
# a summary (informational).

require "json"

require_relative "lib/data_support"

module ValidateCorpora
  SCHEMA = File.expand_path("../schema/corpus.schema.json", __dir__)
  module_function

  def case_signature(test_case)
    [test_case["name"].to_s, test_case["input"].to_s, test_case["entry"].to_s]
  end

  def token_stream_errors(test_case)
    errors = []
    cursor = 0
    Array(test_case["tokens"]).each_with_index do |token, index|
      unless token["offset"] == cursor
        errors << "#{test_case['name']}: token #{index} offset #{token['offset']} != #{cursor}"
        break
      end
      cursor += token["length"].to_i
    end
    expected = test_case["input"].to_s.bytesize
    errors << "#{test_case['name']}: token stream covers #{cursor} bytes, input has #{expected}" unless cursor == expected
    errors
  end

  def validate_language(root, id, stats)
    corpus_path = File.join(root, "languages", id, "corpus", "corpus.json")
    corpus = JSON.parse(File.read(corpus_path))
    errors = Semalume::DataSupport.schema_errors(corpus, SCHEMA).map { |e| "#{id}: corpus schema: #{e}" }
    cases = corpus["cases"]
    cases.each { |test_case| errors.concat(token_stream_errors(test_case).map { |e| "#{id}: #{e}" }) }

    case_names = cases.map { |test_case| case_signature(test_case) }.sort
    cases_path = File.join(root, "languages", id, "corpus", "cases.json")
    if File.file?(cases_path)
      declared = JSON.parse(File.read(cases_path))
      declared_names = declared.map { |test_case| case_signature(test_case) }.sort
      if declared_names != case_names
        missing = case_names - declared_names
        extra = declared_names - case_names
        errors << "#{id}: cases.json out of sync with corpus.json " \
                  "(missing #{missing.map(&:first).join(', ')})" \
                  "#{extra.empty? ? '' : " (extra #{extra.map(&:first).join(', ')})"}"
      end
    end

    tags = cases.flat_map { |test_case| Array(test_case["tags"]) }
    stats[:themes][id] = {
      "cases" => cases.length,
      "empty_inputs" => cases.count { |test_case| test_case["input"].to_s.empty? },
      "embedded" => tags.count("embedded"),
      "crlf" => tags.count("crlf"),
      "recovery" => tags.count("recovery"),
      "diagnostic_cases" => cases.count { |test_case| !Array(test_case["diagnostics"]).empty? },
      "has_embed_or_delegate" => begin
        smls = File.join(root, "languages", id, "#{id}.smls")
        File.file?(smls) && File.read(smls).match?(/^\s*(embed|delegate)\s/)
      end,
    }
    errors
  end

  def main(argv)
    root = File.expand_path("..", __dir__)
    stats = { themes: {} }
    ids = Dir.children(File.join(root, "languages")).sort.select do |id|
      File.file?(File.join(root, "languages", id, "corpus", "corpus.json"))
    end
    errors = ids.flat_map { |id| validate_language(root, id, stats) }

    embed_languages = stats[:themes].select { |_id, entry| entry["has_embed_or_delegate"] }
    missing_embedded = embed_languages.reject { |_id, entry| entry["embedded"].positive? }.keys
    total_cases = stats[:themes].values.sum { |entry| entry["cases"] }
    puts "corpora validated: #{ids.length} languages, #{total_cases} cases"
    puts "coverage: embedded cases=#{stats[:themes].values.sum { |e| e['embedded'] }}, " \
         "crlf=#{stats[:themes].values.sum { |e| e['crlf'] }}, " \
         "recovery=#{stats[:themes].values.sum { |e| e['recovery'] }}, " \
         "diagnostic cases=#{stats[:themes].values.sum { |e| e['diagnostic_cases'] }}"
    puts "embed/delegate languages without an embedded-tagged case: #{missing_embedded.length}" \
         "#{missing_embedded.empty? ? '' : " (#{missing_embedded.first(8).join(', ')}#{missing_embedded.length > 8 ? ', ...' : ''})"}"
    File.write(File.join(root, "receipts", "corpus-coverage.json"),
               JSON.pretty_generate({ "kind" => "semalume.corpus-coverage", "schema_version" => "1.0.0",
                                      "languages" => stats[:themes] }) + "\n") if argv.include?("--write-receipt")
    unless errors.empty?
      errors.first(40).each { |error| warn "corpus: #{error}" }
      warn "corpus validation: #{errors.length} error(s)" if errors.length > 40
      return 1
    end
    0
  end
end

exit(ValidateCorpora.main(ARGV)) if $PROGRAM_NAME == __FILE__
