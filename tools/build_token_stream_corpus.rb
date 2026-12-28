#!/usr/bin/env ruby
# frozen_string_literal: true

# Deterministically expands conformance/token-stream.json with corpus-sampled
# vectors and fixed-seed malformed mutations. Requires built language artifacts
# (default ../build/artifacts) and the semalume-ruby runtime.
#
#   ruby tools/build_token_stream_corpus.rb            write the fixture
#   ruby tools/build_token_stream_corpus.rb --check    fail if the fixture differs

require "digest"
require "json"
require "optparse"

begin
  require "semalume"
rescue LoadError
  $LOAD_PATH.unshift(File.expand_path("../../semalume-ruby/lib", __dir__))
  require "semalume"
end

module TokenStreamCorpusBuilder
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "conformance", "token-stream.json")
  SEED = 20_261_227
  CORPUS_LANGUAGES = %w[
    json ruby python html css javascript adoc yaml
    xml sql c cpp java go rust typescript
  ].freeze
  MALFORMED_LANGUAGES = %w[json ruby python javascript sql xml].freeze
  MALFORMED_MUTATIONS = %w[truncate drop_middle duplicate_char unclosed_quote].freeze
  MAX_CASE_BYTES = 900

  module_function

  def sha256(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def deep_sort(value)
    case value
    when Hash
      value.keys.sort.to_h { |key| [key, deep_sort(value[key])] }
    when Array
      value.map { |item| deep_sort(item) }
    else
      value
    end
  end

  def runtime_for(language, artifacts_dir)
    base = File.join(artifacts_dir, "languages", language, language)
    grammar = File.read("#{base}.parg.json")
    classification = File.read("#{base}.smls.json")
    embedded = JSON.parse(classification).fetch("embedded", []).map do |entry|
      embedded_language = entry.fetch("language")
      embedded_base = File.join(artifacts_dir, "languages", embedded_language, embedded_language)
      {
        language: embedded_language,
        grammar_json: File.read("#{embedded_base}.parg.json"),
        classification_json: File.read("#{embedded_base}.smls.json")
      }
    end
    runtime = Semalume::Runtime.new(
      grammar_json: grammar,
      classification_json: classification,
      language: language,
      embedded: embedded
    )
    [runtime, embedded.map { |entry| entry[:language] }.uniq.sort]
  end

  def normalize_tokens(payload)
    payload.fetch("tokens").map do |token|
      record = {
        "offset" => token.fetch("offset"),
        "length" => token.fetch("length"),
        "line" => token.fetch("line"),
        "column" => token.fetch("column"),
        "role" => token.fetch("role"),
        "modifiers" => token.fetch("modifiers", [])
      }
      record["language"] = token["language"] if token["language"]
      record
    end
  end

  def normalize_diagnostics(payload)
    fields = %w[code severity message offset endOffset line column]
    payload.fetch("diagnostics").map do |diagnostic|
      fields.each_with_object({}) do |field, record|
        record[field] = diagnostic[field] if diagnostic.key?(field) && !diagnostic[field].nil?
      end
    end
  end

  def tokenize(runtime, input)
    payload = JSON.parse(runtime.tokenize_json(input))
    {
      "tokens" => normalize_tokens(payload),
      "diagnostics" => normalize_diagnostics(payload)
    }
  end

  def corpus_cases(language)
    path = File.join(ROOT, "languages", language, "corpus", "cases.json")
    cases = JSON.parse(File.read(path)).select do |entry|
      input = entry["input"].to_s
      !input.empty? && input.bytesize <= MAX_CASE_BYTES
    end
    cases.sort_by! { |entry| entry["name"].to_s }
    raise "no usable corpus cases for #{language}" if cases.empty?

    preferred = cases.find { |entry| entry["name"].to_s == "program" } ||
      cases.find { |entry| Array(entry["tags"]).include?("valid") } ||
      cases.first
    edge = cases.find { |entry| entry != preferred && (Array(entry["tags"]) & %w[edge recovery utf8 crlf]).any? } ||
      cases.find { |entry| entry != preferred } ||
      preferred
    [preferred, edge].uniq
  end

  def mutate(input, mutation, seed)
    chars = input.chars
    return input if chars.empty?

    case mutation
    when "truncate"
      keep = [chars.length / 2, 1].max
      chars.first(keep).join
    when "drop_middle"
      start = chars.length / 3
      finish = [start + [chars.length / 4, 1].max, chars.length].min
      (chars[0...start] + chars[finish..].to_a).join
    when "duplicate_char"
      index = seed % chars.length
      chars.dup.insert(index, chars[index]).join
    when "unclosed_quote"
      "#{input}\""
    else
      raise "unknown mutation: #{mutation}"
    end
  end

  def build(existing, artifacts_dir)
    existing_vectors = existing.fetch("vectors").reject { |vector| vector.key?("source") }
    vectors = existing_vectors.dup

    CORPUS_LANGUAGES.each do |language|
      runtime, embedded = runtime_for(language, artifacts_dir)
      corpus_cases(language).each do |entry|
        input = entry.fetch("input")
        vectors << {
          "name" => "corpus-#{language}-#{entry.fetch('name')}",
          "language" => language,
          "input" => input,
          "embedded" => embedded,
          "source" => {
            "kind" => "corpus",
            "path" => "languages/#{language}/corpus/cases.json",
            "case" => entry.fetch("name"),
            "input_sha256" => sha256(input)
          }
        }.merge(tokenize(runtime, input))
      end
    end

    MALFORMED_LANGUAGES.each_with_index do |language, language_index|
      runtime, embedded = runtime_for(language, artifacts_dir)
      base_entry = corpus_cases(language).first
      base_input = base_entry.fetch("input")
      MALFORMED_MUTATIONS.each_with_index do |mutation, mutation_index|
        seed = SEED + language_index * 100 + mutation_index
        input = mutate(base_input, mutation, seed)
        next if input.empty?

        vectors << {
          "name" => "malformed-#{language}-#{mutation}",
          "language" => language,
          "input" => input,
          "embedded" => embedded,
          "source" => {
            "kind" => "malformed",
            "base" => "corpus-#{language}-#{base_entry.fetch('name')}",
            "mutation" => mutation,
            "seed" => seed,
            "input_sha256" => sha256(input)
          }
        }.merge(tokenize(runtime, input))
      end
    end

    {
      "kind" => existing.fetch("kind"),
      "schema_version" => existing.fetch("schema_version"),
      "profile" => existing.fetch("profile"),
      "generator" => {
        "tool" => "tools/build_token_stream_corpus.rb",
        "seed" => SEED,
        "corpus_languages" => CORPUS_LANGUAGES,
        "malformed_languages" => MALFORMED_LANGUAGES,
        "malformed_mutations" => MALFORMED_MUTATIONS
      },
      "vectors" => vectors
    }
  end

  def main
    artifacts_dir = File.expand_path("../build/artifacts", ROOT)
    check = false
    OptionParser.new do |opts|
      opts.banner = "usage: build_token_stream_corpus.rb [--artifacts DIR] [--check]"
      opts.on("--artifacts DIR", "Built artifacts directory") { |value| artifacts_dir = File.expand_path(value) }
      opts.on("--check", "Fail when the fixture differs instead of writing") { check = true }
    end.parse!

    existing = JSON.parse(File.read(FIXTURE))
    fixture = build(existing, artifacts_dir)
    text = "#{JSON.pretty_generate(deep_sort(fixture))}\n"
    if check
      if text == File.read(FIXTURE)
        puts "token-stream corpus fixture up to date (#{fixture['vectors'].length} vectors)"
        0
      else
        warn "token-stream corpus fixture is stale; run ruby tools/build_token_stream_corpus.rb"
        1
      end
    else
      File.write(FIXTURE, text)
      puts "token-stream corpus fixture: #{fixture['vectors'].length} vectors across " \
        "#{CORPUS_LANGUAGES.length} corpus languages + #{MALFORMED_LANGUAGES.length * MALFORMED_MUTATIONS.length} malformed variants"
      0
    end
  end
end

exit(TokenStreamCorpusBuilder.main) if $PROGRAM_NAME == __FILE__
